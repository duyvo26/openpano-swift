//
//  EquirectangularProjector.swift
//  openpano
//
//  Sensor-based equirectangular projection engine.
//  Projects captured images onto an equirectangular canvas using ARKit
//  camera orientation/position data (no feature matching needed).
//

import UIKit
import simd
import Accelerate

private struct SendablePointer<T>: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<T>
}

// MARK: - Input Type

/// A single captured image with its ARKit camera pose and intrinsics.
/// Immutable value type holding an (effectively immutable) CGImage, so it is
/// safe to hand to a background executor for projection.
struct OrientedCapture: @unchecked Sendable {
    let cgImage: CGImage               // full-res raw (no orientation rotation)
    let cameraTransform: simd_float4x4 // ARFrame.camera.transform
    let intrinsics: simd_float3x3      // ARFrame.camera.intrinsics
    let imageResolution: CGSize        // ARFrame.camera.imageResolution
    let exposureDuration: Double       // ARFrame.camera.exposureDuration
    let ambientIntensity: Float?       // ARFrame.lightEstimate?.ambientIntensity
}

// MARK: - Projector

/// Projects oriented captures onto an equirectangular canvas using inverse mapping.
///
/// Algorithm (per output pixel):
///   1. Convert (px, py) -> spherical (theta, phi) -> world-space direction from reference center
///   2. Reproject with estimated scene depth D to account for camera translation
///   3. Project onto each capture's image plane using intrinsics
///   4. Sample bilinearly + low-frequency color correction + vignetting compensation
///   5. Blend with angular/edge/proximity weights
actor EquirectangularProjector {

    /// Approximate scene distance (meters) used to compensate translation parallax.
    private static let estimatedSceneDepth: Float = 5.0
    /// Blend sharpness between overlapping captures.
    private static let angularExponent: Float = 96
    /// Outer fraction of the image used for edge feathering.
    private static let featherZone: Float = 0.2
    /// Proximity sigma (meters): captures farther than this from the reference get less weight.
    private static let proximitySigma: Float = 0.35

    nonisolated func project(
        captures: [OrientedCapture],
        outputWidth: Int = 4096,
        outputHeight: Int = 2048
    ) async -> UIImage? {
        guard !captures.isEmpty else { return nil }

        // Pre-decode all images into raw pixel buffers for fast sampling
        let decodedCaptures = captures.compactMap { DecodedCapture(from: $0) }
        guard !decodedCaptures.isEmpty else { return nil }

        let W = outputWidth
        let H = outputHeight

        // Allocate output RGBA buffer
        let bytesPerPixel = 4
        let bytesPerRow = W * bytesPerPixel
        let bufferSize = H * bytesPerRow
        let outputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        outputBuffer.initialize(repeating: 0, count: bufferSize)

        // Accumulation buffers (weight per pixel for blending)
        let colorAccum = UnsafeMutablePointer<Float>.allocate(capacity: W * H * 3)
        let weightAccum = UnsafeMutablePointer<Float>.allocate(capacity: W * H)
        let coverageAccum = UnsafeMutablePointer<Float>.allocate(capacity: W * H)
        colorAccum.initialize(repeating: 0, count: W * H * 3)
        weightAccum.initialize(repeating: 0, count: W * H)
        coverageAccum.initialize(repeating: 0, count: W * H)

        // Global photometric references (per-channel means + exposure + ambient light)
        let n = Float(decodedCaptures.count)
        var refR: Float = 0, refG: Float = 0, refB: Float = 0
        var refExposure: Double = 0
        var refAmbient: Float = 0
        var ambientCount: Float = 0
        var refPosition = simd_float3(repeating: 0)
        for decoded in decodedCaptures {
            refR += decoded.meanR
            refG += decoded.meanG
            refB += decoded.meanB
            refExposure += decoded.exposureDuration
            if let amb = decoded.ambientIntensity, amb > 0 {
                refAmbient += amb
                ambientCount += 1
            }
            refPosition += decoded.cameraPosition
        }
        refR = max(refR / n, 1)
        refG = max(refG / n, 1)
        refB = max(refB / n, 1)
        refExposure /= Double(max(n, 1))
        if ambientCount > 0 { refAmbient /= ambientCount }
        refPosition /= n

        // Pre-compute per-capture data with photometric gain & proximity weight
        let captureData = decodedCaptures.map { decoded -> PrecomputedCapture in
            var exposureFactor: Float = 1
            if decoded.exposureDuration > 0 && refExposure > 0 {
                let ratio = Float(refExposure / decoded.exposureDuration)
                exposureFactor = powf(max(ratio, 0.2), 0.30)
            }
            if let amb = decoded.ambientIntensity, amb > 0, refAmbient > 0 {
                let ratio = refAmbient / amb
                exposureFactor *= powf(max(ratio, 0.2), 0.30)
            }
            exposureFactor = max(0.8, min(1.25, exposureFactor))

            let gainR = max(0.55, min(1.9, refR / max(decoded.meanR, 1))) * exposureFactor
            let gainG = max(0.55, min(1.9, refG / max(decoded.meanG, 1))) * exposureFactor
            let gainB = max(0.55, min(1.9, refB / max(decoded.meanB, 1))) * exposureFactor

            return PrecomputedCapture(
                from: decoded,
                gainR: gainR,
                gainG: gainG,
                gainB: gainB,
                referencePosition: refPosition
            )
        }

        let wF = Float(W)
        let hF = Float(H)
        let depth = Self.estimatedSceneDepth
        let angularExponent = Self.angularExponent
        let featherZone = Self.featherZone

        // Process rows in parallel
        let _colorAccum = SendablePointer(pointer: colorAccum)
        let _weightAccum = SendablePointer(pointer: weightAccum)
        let _coverageAccum = SendablePointer(pointer: coverageAccum)

        DispatchQueue.concurrentPerform(iterations: H) { py in
            let colorAccum = _colorAccum.pointer
            let weightAccum = _weightAccum.pointer
            let coverageAccum = _coverageAccum.pointer

            let phi = Float.pi / 2.0 - (Float(py) + 0.5) / hF * Float.pi  // latitude
            let cosPhi = cos(phi)
            let sinPhi = sin(phi)

            for px in 0..<W {
                let theta = (Float(px) + 0.5) / wF * 2.0 * Float.pi - Float.pi  // longitude
                let sinTheta = sin(theta)
                let cosTheta = cos(theta)

                // World-space direction on unit sphere (ray from reference center)
                let dWorld = simd_float3(
                    cosPhi * sinTheta,
                    sinPhi,
                    cosPhi * cosTheta
                )

                // Estimated 3D point along this ray at scene depth D
                let pointToScene = dWorld * depth

                var rSum: Float = 0
                var gSum: Float = 0
                var bSum: Float = 0
                var wSum: Float = 0
                var maxEdge: Float = 0

                for cap in captureData {
                    // Direction from this capture's position to the estimated scene point
                    let rel = pointToScene - cap.positionOffset
                    let relLen = simd_length(rel)
                    let dirWorld = relLen > 1e-5 ? rel / relLen : dWorld

                    // Transform world direction to camera space
                    let dCam = cap.rotationTranspose * dirWorld

                    // Camera looks along -Z; skip if point is behind camera
                    guard dCam.z < -1e-6 else { continue }

                    let invZ = -1.0 / dCam.z

                    // Project to pixel coordinates using intrinsics.
                    // ARKit camera space: +Y is up, but image +v is down,
                    // so negate Y when projecting to image coordinates.
                    let u = cap.fx * dCam.x * invZ + cap.cx
                    let v = -cap.fy * dCam.y * invZ + cap.cy

                    // Check bounds (with 0.5px margin for bilinear)
                    guard u >= 0.5, u < cap.widthF - 0.5,
                          v >= 0.5, v < cap.heightF - 0.5 else { continue }

                    // Bilinear sample + local color correction + vignetting compensation
                    let (r, g, b) = cap.decoded.sampleFinal(
                        u: u,
                        v: v,
                        gainR: cap.gainR,
                        gainG: cap.gainG,
                        gainB: cap.gainB
                    )

                    // Angular weight: prefer the capture facing most directly at this direction.
                    let cosAngle = simd_dot(dWorld, cap.opticalAxis)
                    let angularWeight = powf(max(cosAngle, 0), angularExponent)

                    // Edge feathering: avoid sampling near image borders
                    let edgeX = min(u, cap.widthF - 1.0 - u) / cap.widthF
                    let edgeY = min(v, cap.heightF - 1.0 - v) / cap.heightF
                    let edgeDist = min(edgeX, edgeY)
                    let edgeWeight = min(edgeDist / featherZone, 1.0)

                    let weight = angularWeight * edgeWeight * cap.proximityWeight

                    guard weight > 0 else { continue }

                    rSum += r * weight
                    gSum += g * weight
                    bSum += b * weight
                    wSum += weight
                    maxEdge = max(maxEdge, edgeWeight)
                }

                let pixelIndex = py * W + px

                if wSum > 0 {
                    colorAccum[pixelIndex * 3 + 0] = rSum
                    colorAccum[pixelIndex * 3 + 1] = gSum
                    colorAccum[pixelIndex * 3 + 2] = bSum
                    weightAccum[pixelIndex] = wSum
                    coverageAccum[pixelIndex] = maxEdge
                }
            }
        }

        // Normalize and write to output buffer
        let _outputBuffer = SendablePointer(pointer: outputBuffer)

        DispatchQueue.concurrentPerform(iterations: H) { py in
            let colorAccum = _colorAccum.pointer
            let weightAccum = _weightAccum.pointer
            let coverageAccum = _coverageAccum.pointer
            let outputBuffer = _outputBuffer.pointer

            for px in 0..<W {
                let pixelIndex = py * W + px
                let w = weightAccum[pixelIndex]
                let offset = pixelIndex * bytesPerPixel

                if w > 0 {
                    let invW = 1.0 / w
                    // Gentle fade only at the true boundary of total coverage.
                    let fade = min(coverageAccum[pixelIndex] / 0.04, 1.0)
                    outputBuffer[offset + 0] = clampToUInt8(colorAccum[pixelIndex * 3 + 0] * invW * fade)
                    outputBuffer[offset + 1] = clampToUInt8(colorAccum[pixelIndex * 3 + 1] * invW * fade)
                    outputBuffer[offset + 2] = clampToUInt8(colorAccum[pixelIndex * 3 + 2] * invW * fade)
                }
                // All pixels opaque (uncovered = black)
                outputBuffer[offset + 3] = 255
            }
        }

        // Create CGImage from buffer
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)

        let image: UIImage?
        if let context = CGContext(
            data: outputBuffer,
            width: W,
            height: H,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ), let cgImage = context.makeImage() {
            image = UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
        } else {
            image = nil
        }

        // Cleanup
        colorAccum.deallocate()
        weightAccum.deallocate()
        coverageAccum.deallocate()
        outputBuffer.deallocate()

        return image
    }
}

// MARK: - Decoded Capture (raw pixel data)

/// Holds decoded pixel data for fast bilinear sampling, plus photometric stats.
private final class DecodedCapture {
    let pixels: UnsafeMutablePointer<UInt8>
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let cameraTransform: simd_float4x4
    let cameraPosition: simd_float3
    let intrinsics: simd_float3x3
    let imageResolution: CGSize
    let exposureDuration: Double
    let ambientIntensity: Float?

    var meanR: Float = 1
    var meanG: Float = 1
    var meanB: Float = 1

    static let gridW = 8
    static let gridH = 6
    var cellGainR: [Float] = []
    var cellGainG: [Float] = []
    var cellGainB: [Float] = []

    init?(from capture: OrientedCapture) {
        let cg = capture.cgImage
        self.width = cg.width
        self.height = cg.height
        self.bytesPerRow = width * 4
        self.cameraTransform = capture.cameraTransform
        self.cameraPosition = simd_float3(
            capture.cameraTransform.columns.3.x,
            capture.cameraTransform.columns.3.y,
            capture.cameraTransform.columns.3.z
        )
        self.intrinsics = capture.intrinsics
        self.imageResolution = capture.imageResolution
        self.exposureDuration = capture.exposureDuration
        self.ambientIntensity = capture.ambientIntensity

        let bufferSize = height * bytesPerRow
        self.pixels = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            pixels.deallocate()
            return nil
        }

        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Sample statistics: global per-channel means + low-res grid means.
        let GW = Self.gridW
        let GH = Self.gridH
        let cells = GW * GH
        var cellSumR = [Float](repeating: 0, count: cells)
        var cellSumG = [Float](repeating: 0, count: cells)
        var cellSumB = [Float](repeating: 0, count: cells)
        var cellCnt = [Float](repeating: 0, count: cells)

        var totalR: Float = 0
        var totalG: Float = 0
        var totalB: Float = 0
        var totalCount: Float = 0
        let step = max(1, min(width, height) / 120)
        var yy = step / 2
        while yy < height {
            let gy = min(GH - 1, yy * GH / max(height, 1))
            var xx = step / 2
            while xx < width {
                let gx = min(GW - 1, xx * GW / max(width, 1))
                let p = yy * bytesPerRow + xx * 4
                let rr = Float(pixels[p])
                let gg = Float(pixels[p + 1])
                let bb = Float(pixels[p + 2])
                totalR += rr
                totalG += gg
                totalB += bb
                totalCount += 1
                let ci = gy * GW + gx
                cellSumR[ci] += rr
                cellSumG[ci] += gg
                cellSumB[ci] += bb
                cellCnt[ci] += 1
                xx += step
            }
            yy += step
        }

        if totalCount > 0 {
            meanR = max(totalR / totalCount, 1)
            meanG = max(totalG / totalCount, 1)
            meanB = max(totalB / totalCount, 1)
        }

        // Low-frequency per-cell gains relative to the capture's own mean.
        var rawR = [Float](repeating: 1, count: cells)
        var rawG = [Float](repeating: 1, count: cells)
        var rawB = [Float](repeating: 1, count: cells)
        for i in 0..<cells {
            let c = max(cellCnt[i], 1)
            rawR[i] = max(0.78, min(1.28, meanR / max(cellSumR[i] / c, 1)))
            rawG[i] = max(0.78, min(1.28, meanG / max(cellSumG[i] / c, 1)))
            rawB[i] = max(0.78, min(1.28, meanB / max(cellSumB[i] / c, 1)))
        }
        // 3x3 smoothing to avoid visible grid banding.
        func smooth(_ src: [Float]) -> [Float] {
            var dst = src
            for y in 0..<GH {
                for x in 0..<GW {
                    var sum: Float = 0
                    var wsum: Float = 0
                    for dy in -1...1 {
                        for dx in -1...1 {
                            let nx = x + dx
                            let ny = y + dy
                            guard nx >= 0, nx < GW, ny >= 0, ny < GH else { continue }
                            let w: Float = (dx == 0 && dy == 0) ? 4 : ((dx == 0 || dy == 0) ? 2 : 1)
                            sum += src[ny * GW + nx] * w
                            wsum += w
                        }
                    }
                    dst[y * GW + x] = sum / max(wsum, 1)
                }
            }
            return dst
        }
        cellGainR = smooth(rawR)
        cellGainG = smooth(rawG)
        cellGainB = smooth(rawB)
    }

    deinit {
        pixels.deallocate()
    }

    /// Bilinear interpolation sampling at fractional coordinates.
    private func sampleBilinear(u: Float, v: Float) -> (Float, Float, Float) {
        let x0 = Int(u)
        let y0 = Int(v)
        let x1 = min(x0 + 1, width - 1)
        let y1 = min(y0 + 1, height - 1)

        let fx = u - Float(x0)
        let fy = v - Float(y0)
        let fx1 = 1.0 - fx
        let fy1 = 1.0 - fy

        let w00 = fx1 * fy1
        let w10 = fx * fy1
        let w01 = fx1 * fy
        let w11 = fx * fy

        let p00 = y0 * bytesPerRow + x0 * 4
        let p10 = y0 * bytesPerRow + x1 * 4
        let p01 = y1 * bytesPerRow + x0 * 4
        let p11 = y1 * bytesPerRow + x1 * 4

        let r = Float(pixels[p00]) * w00 + Float(pixels[p10]) * w10 +
                Float(pixels[p01]) * w01 + Float(pixels[p11]) * w11
        let g = Float(pixels[p00 + 1]) * w00 + Float(pixels[p10 + 1]) * w10 +
                Float(pixels[p01 + 1]) * w01 + Float(pixels[p11 + 1]) * w11
        let b = Float(pixels[p00 + 2]) * w00 + Float(pixels[p10 + 2]) * w10 +
                Float(pixels[p01 + 2]) * w01 + Float(pixels[p11 + 2]) * w11

        return (r, g, b)
    }

    /// Interpolated low-frequency cell gains at image coordinates (u, v).
    private func cellGainAt(u: Float, v: Float) -> (Float, Float, Float) {
        let GW = Float(Self.gridW)
        let GH = Float(Self.gridH)
        let gx = u / Float(width) * GW - 0.5
        let gy = v / Float(height) * GH - 0.5
        let fx0 = Int(floor(gx))
        let fy0 = Int(floor(gy))
        let tx = gx - Float(fx0)
        let ty = gy - Float(fy0)
        let x0 = max(0, min(Self.gridW - 1, fx0))
        let y0 = max(0, min(Self.gridH - 1, fy0))
        let x1 = max(0, min(Self.gridW - 1, fx0 + 1))
        let y1 = max(0, min(Self.gridH - 1, fy0 + 1))
        let i00 = y0 * Self.gridW + x0
        let i10 = y0 * Self.gridW + x1
        let i01 = y1 * Self.gridW + x0
        let i11 = y1 * Self.gridW + x1
        let w00 = (1 - tx) * (1 - ty)
        let w10 = tx * (1 - ty)
        let w01 = (1 - tx) * ty
        let w11 = tx * ty
        let r = cellGainR[i00] * w00 + cellGainR[i10] * w10 + cellGainR[i01] * w01 + cellGainR[i11] * w11
        let g = cellGainG[i00] * w00 + cellGainG[i10] * w10 + cellGainG[i01] * w01 + cellGainG[i11] * w11
        let b = cellGainB[i00] * w00 + cellGainB[i10] * w10 + cellGainB[i01] * w01 + cellGainB[i11] * w11
        return (r, g, b)
    }

    /// Final corrected sample: bilinear color × global gain × local cell gain × vignetting.
    func sampleFinal(u: Float, v: Float, gainR: Float, gainG: Float, gainB: Float) -> (Float, Float, Float) {
        let (r, g, b) = sampleBilinear(u: u, v: v)

        // Low-frequency uneven lighting / vignetting compensation via gain grid
        let (cr, cg, cb) = cellGainAt(u: u, v: v)

        // Gentle radial vignetting compensation (lens falloff toward corners)
        let nx = (u / Float(width) - 0.5) * 2.0
        let ny = (v / Float(height) - 0.5) * 2.0
        let r2 = nx * nx + ny * ny
        let vig = 1.0 + 0.08 * r2 + 0.05 * r2 * r2

        return (r * gainR * cr * vig,
                g * gainG * cg * vig,
                b * gainB * cb * vig)
    }
}

// MARK: - Precomputed Capture Data

/// Pre-extracted rotation, intrinsics and photometric data for inner-loop performance.
private struct PrecomputedCapture: @unchecked Sendable {
    let decoded: DecodedCapture
    let rotationTranspose: simd_float3x3
    let opticalAxis: simd_float3  // camera forward direction in world space
    let positionOffset: simd_float3 // camera position relative to reference center
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float
    let widthF: Float
    let heightF: Float
    let gainR: Float
    let gainG: Float
    let gainB: Float
    let proximityWeight: Float

    init(
        from decoded: DecodedCapture,
        gainR: Float,
        gainG: Float,
        gainB: Float,
        referencePosition: simd_float3
    ) {
        self.decoded = decoded
        self.gainR = gainR
        self.gainG = gainG
        self.gainB = gainB

        let t = decoded.cameraTransform
        let rotation = simd_float3x3(
            simd_float3(t.columns.0.x, t.columns.0.y, t.columns.0.z),
            simd_float3(t.columns.1.x, t.columns.1.y, t.columns.1.z),
            simd_float3(t.columns.2.x, t.columns.2.y, t.columns.2.z)
        )
        self.rotationTranspose = rotation.transpose

        // Offset of this capture's camera from the reference center (translation)
        self.positionOffset = decoded.cameraPosition - referencePosition

        // Proximity weight: captures far from the reference position suffer more parallax
        let dist = simd_length(positionOffset)
        let sigma = Self.proximitySigma
        self.proximityWeight = max(0.15, expf(-(dist * dist) / (sigma * sigma)))

        // Camera forward = -Z in camera space -> in world space = -R.column(2)
        let col2 = simd_float3(t.columns.2.x, t.columns.2.y, t.columns.2.z)
        self.opticalAxis = -col2

        // Scale intrinsics to the actual decoded CGImage size.
        let intrinsics = decoded.intrinsics
        let scaleX = Float(decoded.width) / Float(decoded.imageResolution.width)
        let scaleY = Float(decoded.height) / Float(decoded.imageResolution.height)

        self.fx = intrinsics[0][0] * scaleX
        self.fy = intrinsics[1][1] * scaleY
        self.cx = intrinsics[2][0] * scaleX
        self.cy = intrinsics[2][1] * scaleY

        self.widthF = Float(decoded.width)
        self.heightF = Float(decoded.height)
    }

    private static let proximitySigma: Float = 0.35
}

// MARK: - Helpers

@inline(__always)
private func clampToUInt8(_ value: Float) -> UInt8 {
    return UInt8(max(0, min(255, value + 0.5)))
}