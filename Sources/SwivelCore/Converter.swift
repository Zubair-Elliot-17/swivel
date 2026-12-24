import Accelerate
import Foundation
import ImageIO
import UniformTypeIdentifiers
import libwebp
import os

let convertLog = Logger(subsystem: "dev.zubair.swivel", category: "convert")

struct ConvertError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Converts dropped files off the main actor; outputs go next to the source and never overwrite.
public enum Converter {
    /// JPEG/HEIC quality when the setting is absent or not a number.
    public static let defaultQuality = 0.85

    /// The stored quality setting, cleaned: a number clamps to 0.5...1; absent, NaN or any other type is the default.
    public static func quality(_ raw: Any?) -> Double {
        guard let value = (raw as? NSNumber)?.doubleValue, !value.isNaN else { return defaultQuality }
        return min(max(value, 0.5), 1)
    }

    /// Never throws: skips and errors come back as an `Outcome`. `quality` applies to JPEG and HEIC output.
    public static func convert(_ source: URL, to target: ImageFormat, quality: Double = defaultQuality) async -> Outcome {
        if isPDF(source) { return renderPDF(source, to: target, quality: quality) }
        let src = CGImageSourceCreateWithURL(source as CFURL, nil)
        let type = src.flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
        let count = src.map(CGImageSourceGetCount) ?? 0
        if let reason = skipReason(sourceType: type, imageCount: count, target: target) {
            return skipped(source, reason)
        }
        do {
            let data = try encode(src!, to: target, quality: quality)
            // Only the primary frame is encoded, so extra frames make it partial.
            return .converted(source: source, outputs: [try claim(data, source: source, ext: target.fileExtension)], complete: count <= 1)
        } catch {
            return failed(source, error)
        }
    }

    /// A file that exists but won't open (no read permission) isn't "not an image" or "not supported", nor is one that is gone; folders keep the reason.
    static func skipped(_ source: URL, _ reason: SkipReason) -> Outcome {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDir) else { return .skipped(source: source, .missing) }
        let unreadable = (reason == .notImage || reason == .notSupported) && !isDir.boolValue && !FileManager.default.isReadableFile(atPath: source.path)
        return .skipped(source: source, unreadable ? .unreadable : reason)
    }

    static func failed(_ source: URL, _ error: Error) -> Outcome {
        let full = error.localizedDescription, short = menuReason(for: error)
        return .failed(source: source, reason: short, detail: short == full ? nil : full)
    }

    /// Converts `urls` with at most `maxInFlight` decodes at once (each holds a full bitmap); keeps input order.
    public static func convertBatch(
        _ urls: [URL], to target: ImageFormat, quality: Double = defaultQuality, maxInFlight: Int = 4
    ) async -> [Outcome] {
        await window(urls, maxInFlight: maxInFlight) { await convert($0, to: target, quality: quality) }
    }

    /// Runs `job` per URL with at most `maxInFlight` at once; keeps input order.
    /// Once cancelled, jobs not yet started fail "cancelled"; running ones finish or stop on their own.
    static func window(_ urls: [URL], maxInFlight: Int, job: @escaping @Sendable (URL) async -> Outcome) async -> [Outcome] {
        let job: @Sendable (URL) async -> Outcome = { Task.isCancelled ? .failed(source: $0, reason: "cancelled") : await job($0) }
        return await withTaskGroup(of: (Int, Outcome).self) { group in
            var results = [Outcome?](repeating: nil, count: urls.count)
            var next = 0
            // Sliding window: seed the cap, then start one more as each finishes.
            while next < min(max(maxInFlight, 1), urls.count) {
                let i = next
                group.addTask { (i, await job(urls[i])) }
                next += 1
            }
            while let (i, outcome) = await group.next() {
                results[i] = outcome
                if next < urls.count {
                    let j = next
                    group.addTask { (j, await job(urls[j])) }
                    next += 1
                }
            }
            return results.map { $0! }
        }
    }

    /// Encodes the primary image in memory, so a name is claimed only once the bytes exist.
    static func encode(_ src: CGImageSource, to target: ImageFormat, quality: Double) throws -> Data {
        let (width, height) = try pixelSize(src, at: CGImageSourceGetPrimaryImageIndex(src))
        if target == .webp { return try encodeWebP(src, side: max(width, height)) }
        // AddImageFromSource keeps EXIF, orientation and ICC; alpha to JPEG flattens on white.
        return try writeImageIO(target, quality: quality) { CGImageDestinationAddImageFromSource($0, src, CGImageSourceGetPrimaryImageIndex(src), $1) }
    }

    /// Encodes an already-decoded image (PDF pages, lossy frames for a combined PDF).
    static func encode(_ image: CGImage, to target: ImageFormat, quality: Double) throws -> Data {
        if target == .webp { return try encodeWebP(image) }
        return try writeImageIO(target, quality: quality) { CGImageDestinationAddImage($0, image, $1) }
    }

    private static func writeImageIO(_ target: ImageFormat, quality: Double, add: (CGImageDestination, CFDictionary) -> Void) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, target.utType.identifier as CFString, 1, nil)
        else { throw ConvertError("can't write \(target.rawValue)") }
        add(dest, imageIOOptions(target, quality: quality) as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ConvertError("couldn't encode \(target.rawValue)") }
        return data as Data
    }

    /// ImageIO write options for `target`.
    static func imageIOOptions(_ target: ImageFormat, quality: Double) -> [CFString: Any] {
        switch target {
        case .jpeg: [kCGImageDestinationLossyCompressionQuality: quality]
        // HEIC at 1.0 fails ("couldn't encode HEIC") while AV encodes run; 0.99 never did.
        case .heic: [kCGImageDestinationLossyCompressionQuality: min(quality, 0.99)]
        // LZW (5): uncompressed, a blank 2000 px page is 12 MB.
        case .tiff: [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]]
        default: [:]
        }
    }

    /// Pixel size of frame `index`, refusing unreadable sizes and anything over the 200 MP cap.
    static func pixelSize(_ src: CGImageSource, at index: Int) throws -> (width: Int, height: Int) {
        let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any]
        guard let width = props?[kCGImagePropertyPixelWidth] as? Int, let height = props?[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0
        else { throw ConvertError("couldn't read image") }
        // 200 MP is ~800 MB as RGBA; with 4 in flight that stays a few GB, and it stops small-file bombs.
        guard width * height <= 200_000_000 else { throw ConvertError("too large (max 200 MP)") }
        return (width, height)
    }

    /// ImageIO can't write WebP: bake orientation into upright straight-alpha sRGB pixels, then libwebp lossy q75.
    static func encodeWebP(_ src: CGImageSource, side: Int) throws -> Data {
        let index = CGImageSourceGetPrimaryImageIndex(src)
        guard side <= Int(WEBP_MAX_DIMENSION) else { throw webPTooLarge }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, index, options as CFDictionary)
        else { throw ConvertError("couldn't read image") }
        return try encodeWebP(image)
    }

    private static let webPTooLarge = ConvertError("too large for WebP (max \(WEBP_MAX_DIMENSION) px)")

    static func encodeWebP(_ image: CGImage) throws -> Data {
        guard max(image.width, image.height) <= Int(WEBP_MAX_DIMENSION) else { throw webPTooLarge }
        guard let format = vImage_CGImageFormat(
                  bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue))
        else { throw ConvertError("couldn't read image") }
        let buffer = try vImage_Buffer(cgImage: image, format: format)
        defer { buffer.free() }
        var output: UnsafeMutablePointer<UInt8>?
        defer { WebPFree(output) }
        let size = WebPEncodeRGBA(
            buffer.data.assumingMemoryBound(to: UInt8.self), Int32(buffer.width), Int32(buffer.height),
            Int32(buffer.rowBytes), 75, &output)
        guard size > 0, let output else { throw ConvertError("couldn't encode WebP") }
        return Data(bytes: output, count: size)
    }

    /// Writes `data` to the first free "Keep Both" name; `.withoutOverwriting` makes the claim atomic.
    static func claim(_ data: Data, source: URL, ext: String, suffix: String = "") throws -> URL {
        for attempt in 1...9999 {
            let url = OutputName.candidate(for: source, ext: ext, attempt: attempt, suffix: suffix)
            do {
                // shortcut: disk-full may leave partial output, use temp+renamex_np(RENAME_EXCL) if seen
                try data.write(to: url, options: .withoutOverwriting)
                return url
            } catch CocoaError.fileWriteFileExists {
                continue
            }
        }
        throw ConvertError("no free file name")
    }

    /// Gives the finished file `temp` the first free "Keep Both" name, never overwriting.
    static func claim(file temp: URL, source: URL, ext: String) throws -> URL {
        // An empty placeholder claims the name atomically on any volume (link/RENAME_EXCL fail on exFAT), then `temp` replaces it.
        let url = try claim(Data(), source: source, ext: ext)
        guard rename(temp.path, url.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: url)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return url
    }
}
