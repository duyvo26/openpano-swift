//
//  CaptureDebugExport.swift
//  openpano
//
//  Writes raw captures + ARKit metadata to Documents/capture_debug/<timestamp>/
//  when the diagnostic setting is enabled. Used to analyse stitching errors
//  offline (pose drift, parallax, blend seams).
//

import Foundation
import simd
import ImageIO
import UniformTypeIdentifiers

/// Extra per-capture metadata that is not part of `OrientedCapture`.
struct CaptureDebugRecord: Sendable {
    let row: String
    let captureOrder: Int
    let yaw: Float
    let pitch: Float
    let exposureDuration: Double
    let ambientIntensity: Float?
}

enum CaptureDebugExport {
    /// Exports JPEGs (`00.jpg`, `01.jpg`, ...) and `poses.json` next to them.
    static func export(captures: [OrientedCapture], records: [CaptureDebugRecord]) {
        guard !captures.isEmpty else { return }
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let dir = docs.appendingPathComponent("capture_debug/\(stamp)", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return
        }

        var entries: [[String: Any]] = []
        for (index, capture) in captures.enumerated() {
            let file = String(format: "%02d.jpg", index)
            let url = dir.appendingPathComponent(file)
            if let dest = CGImageDestinationCreateWithURL(
                url as CFURL,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) {
                let opts: [CFString: Any] = [
                    kCGImageDestinationLossyCompressionQuality: 0.92
                ]
                CGImageDestinationAddImage(dest, capture.cgImage, opts as CFDictionary)
                CGImageDestinationFinalize(dest)
            }

            let t = capture.cameraTransform
            let transform: [Float] = [
                t.columns.0.x, t.columns.0.y, t.columns.0.z, t.columns.0.w,
                t.columns.1.x, t.columns.1.y, t.columns.1.z, t.columns.1.w,
                t.columns.2.x, t.columns.2.y, t.columns.2.z, t.columns.2.w,
                t.columns.3.x, t.columns.3.y, t.columns.3.z, t.columns.3.w
            ]
            let k = capture.intrinsics
            let intrinsics: [Float] = [
                k.columns.0.x, k.columns.0.y, k.columns.0.z,
                k.columns.1.x, k.columns.1.y, k.columns.1.z,
                k.columns.2.x, k.columns.2.y, k.columns.2.z
            ]

            var entry: [String: Any] = [
                "index": index,
                "file": file,
                "width": capture.cgImage.width,
                "height": capture.cgImage.height,
                "imageResolution": [
                    Double(capture.imageResolution.width),
                    Double(capture.imageResolution.height)
                ],
                "transform": transform,
                "intrinsics": intrinsics,
                "exposureDuration": capture.exposureDuration
            ]
            if let amb = capture.ambientIntensity {
                entry["ambientIntensity"] = Double(amb)
            }
            if index < records.count {
                let rec = records[index]
                entry["row"] = rec.row
                entry["captureOrder"] = rec.captureOrder
                entry["yaw"] = Double(rec.yaw)
                entry["pitch"] = Double(rec.pitch)
            }
            entries.append(entry)
        }

        let root: [String: Any] = [
            "timestamp": stamp,
            "count": entries.count,
            "captures": entries
        ]
        if let data = try? JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys]
        ) {
            try? data.write(to: dir.appendingPathComponent("poses.json"))
        }
    }
}
