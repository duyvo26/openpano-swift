//
//  CoverageCheck.swift
//  openpano
//
//  Spherical coverage analysis for captured frames. Uses the same rotation-only
//  camera model as EquirectangularProjector to find equirectangular cells that
//  are not covered by any captured image (missing angles).
//

import Foundation
import CoreGraphics
import simd

struct CoverageReport {
    let totalCells: Int
    let missingCells: Int
    let missingPolarCells: Int
    let missingMidCells: Int

    var missingFraction: Double {
        Double(missingCells) / Double(max(totalCells, 1))
    }

    /// True when at least 99% of the sphere is covered.
    var isComplete: Bool { missingFraction <= 0.01 }
}

enum SphericalCoverage {
    private struct CameraModel {
        let rotationTranspose: simd_float3x3
        let fx: Float
        let fy: Float
        let cx: Float
        let cy: Float
        let width: Float
        let height: Float
    }

    /// Evaluates how much of the 360° sphere the captured camera frusta cover.
    static func evaluate(
        captures: [OrientedCapture],
        azCells: Int = 120,
        elCells: Int = 60
    ) -> CoverageReport {
        let cameras: [CameraModel] = captures.compactMap { capture in
            let t = capture.cameraTransform
            let rotation = simd_float3x3(
                simd_float3(t.columns.0.x, t.columns.0.y, t.columns.0.z),
                simd_float3(t.columns.1.x, t.columns.1.y, t.columns.1.z),
                simd_float3(t.columns.2.x, t.columns.2.y, t.columns.2.z)
            )
            let k = capture.intrinsics
            let scaleX = Float(capture.cgImage.width) / Float(capture.imageResolution.width)
            let scaleY = Float(capture.cgImage.height) / Float(capture.imageResolution.height)
            return CameraModel(
                rotationTranspose: rotation.transpose,
                fx: k[0][0] * scaleX,
                fy: k[1][1] * scaleY,
                cx: k[2][0] * scaleX,
                cy: k[2][1] * scaleY,
                width: Float(capture.cgImage.width),
                height: Float(capture.cgImage.height)
            )
        }
        guard !cameras.isEmpty else {
            return CoverageReport(totalCells: 0, missingCells: 0, missingPolarCells: 0, missingMidCells: 0)
        }

        let polarLimit = 70.0 * Double.pi / 180.0
        var total = 0
        var missing = 0
        var missingPolar = 0
        var missingMid = 0

        for ey in 0..<elCells {
            let phi = Float.pi / 2.0 - (Float(ey) + 0.5) / Float(elCells) * Float.pi
            let cosPhi = cos(phi)
            let sinPhi = sin(phi)
            for ax in 0..<azCells {
                let theta = (Float(ax) + 0.5) / Float(azCells) * 2.0 * Float.pi - Float.pi
                let direction = simd_float3(cosPhi * sin(theta), sinPhi, cosPhi * cos(theta))

                var covered = false
                for cam in cameras {
                    let dCam = cam.rotationTranspose * direction
                    guard dCam.z < -1e-6 else { continue }
                    let invZ = -1.0 / dCam.z
                    let u = cam.fx * dCam.x * invZ + cam.cx
                    let v = -cam.fy * dCam.y * invZ + cam.cy
                    if u >= 2, u <= cam.width - 2, v >= 2, v <= cam.height - 2 {
                        covered = true
                        break
                    }
                }
                total += 1
                if !covered {
                    missing += 1
                    if abs(Double(phi)) > polarLimit {
                        missingPolar += 1
                    } else {
                        missingMid += 1
                    }
                }
            }
        }
        return CoverageReport(
            totalCells: total,
            missingCells: missing,
            missingPolarCells: missingPolar,
            missingMidCells: missingMid
        )
    }
}
