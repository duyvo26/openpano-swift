//
//  UIImage+Pano.swift
//  openpano
//
//  Image scaling helpers used by capture and the gallery.
//

import UIKit
import ImageIO
import CoreLocation
import UniformTypeIdentifiers

extension UIImage {
    /// Returns a copy scaled so its longest side equals `maxLength`, at 1x scale.
    func resizeToFit(maxLength: CGFloat) -> UIImage {
        let maxSide = max(size.width, size.height)
        guard maxSide > 0 else { return self }
        let scale = maxLength / maxSide
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0 // pixel-accurate, no device scale inflation
        return UIGraphicsImageRenderer(size: newSize, format: format).image { _ in
            self.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}

/// Encodes a UIImage to JPEG data, embedding capture date (EXIF/TIFF) and, if
/// available, GPS coordinates so the location travels with the file.
func jpegDataWithMetadata(
    _ image: UIImage,
    coordinate: CLLocationCoordinate2D?,
    date: Date,
    quality: CGFloat = 0.9
) -> Data? {
    guard let cgImage = image.cgImage else {
        return image.jpegData(compressionQuality: quality)
    }

    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
        data, UTType.jpeg.identifier as CFString, 1, nil
    ) else {
        return image.jpegData(compressionQuality: quality)
    }

    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
    formatter.locale = Locale(identifier: "en_US_POSIX")
    let dateString = formatter.string(from: date)

    var properties: [CFString: Any] = [
        kCGImageDestinationLossyCompressionQuality: quality,
        kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: dateString,
            kCGImagePropertyExifDateTimeDigitized: dateString
        ],
        kCGImagePropertyTIFFDictionary: [
            kCGImagePropertyTIFFDateTime: dateString
        ]
    ]

    if let coordinate {
        properties[kCGImagePropertyGPSDictionary] = [
            kCGImagePropertyGPSLatitude: abs(coordinate.latitude),
            kCGImagePropertyGPSLatitudeRef: coordinate.latitude >= 0 ? "N" : "S",
            kCGImagePropertyGPSLongitude: abs(coordinate.longitude),
            kCGImagePropertyGPSLongitudeRef: coordinate.longitude >= 0 ? "E" : "W",
            kCGImagePropertyGPSTimeStamp: dateString
        ]
    }

    CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
        return image.jpegData(compressionQuality: quality)
    }
    return data as Data
}

// MARK: - Capture settings (shared keys)

enum PanoSettings {
    static let resolutionIndexKey = "pano.outputResolutionIndex"
    static let jpegQualityKey = "pano.jpegQuality"
    static let captureModeKey = "pano.captureRowMode"
    static let captureDebugKey = "pano.captureDebug"

    /// When enabled, raw captures + ARKit poses are written to
    /// Documents/capture_debug/<timestamp>/ for offline stitching diagnostics.
    static var captureDebug: Bool {
        UserDefaults.standard.bool(forKey: captureDebugKey)
    }

    /// 0 = original 3 rows (middle/top/bottom, 28 shots)
    /// 1 = extended 7 rows incl. zenith/nadir (46 shots)
    /// 2 = extended without zenith/nadir (44 shots)
    static var captureRowMode: Int {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: captureModeKey) == nil { return 1 }
        return defaults.integer(forKey: captureModeKey)
    }

    struct Resolution: Identifiable, Hashable {
        let id = UUID()
        let label: String
        let width: Int
        let height: Int
    }
    static let resolutions: [Resolution] = [
        Resolution(label: "4096 × 2048 (default)", width: 4096, height: 2048),
        Resolution(label: "8192 × 4096 (max detail)", width: 8192, height: 4096)
    ]

    struct ResolutionChoice: Identifiable {
        let id: Int
        let resolution: Resolution
    }
    static var resolutionChoices: [ResolutionChoice] {
        resolutions.enumerated().map { ResolutionChoice(id: $0.offset, resolution: $0.element) }
    }

    static var outputSize: (width: Int, height: Int) {
        let idx = UserDefaults.standard.integer(forKey: resolutionIndexKey)
        let safe = (idx >= 0 && idx < resolutions.count) ? idx : 0
        let r = resolutions[safe]
        return (r.width, r.height)
    }

    static var jpegQuality: CGFloat {
        let v = UserDefaults.standard.double(forKey: jpegQualityKey)
        return v > 0 ? CGFloat(v) : 0.95
    }
}

/// Decodes a downsampled thumbnail from a file without fully decoding the
/// source image — keeps the gallery grid memory-light for 4096×2048 panoramas.
func downsampledImage(at url: URL, maxPixelSize: CGFloat) -> UIImage? {
    let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
        return nil
    }
    let scale = UIScreen.main.scale
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize * scale
    ]
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
        return nil
    }
    return UIImage(cgImage: cgImage)
}
