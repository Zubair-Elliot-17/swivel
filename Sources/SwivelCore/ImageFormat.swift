import Foundation
import UniformTypeIdentifiers

/// Image targets on the wheel; raw values are the slice names, so "PDF" and "Text" map to nil.
public enum ImageFormat: String, CaseIterable, Sendable {
    case png = "PNG", jpeg = "JPEG", heic = "HEIC", webp = "WebP", tiff = "TIFF"

    public var fileExtension: String {
        switch self {
        case .png: "png"
        case .jpeg: "jpg"
        case .heic: "heic"
        case .webp: "webp"
        case .tiff: "tiff"
        }
    }

    public var utType: UTType {
        switch self {
        case .png: .png
        case .jpeg: .jpeg
        case .heic: .heic
        case .webp: .webP
        case .tiff: .tiff
        }
    }
}

/// Finder "Keep Both" naming: attempt 1 is `<stem><suffix>.<ext>`, attempt n is `<stem><suffix> n.<ext>`, next to the source.
/// Only an extension macOS knows is dropped, so "Shot at 10.30.45" keeps its 45.
public enum OutputName {
    public static func candidate(for source: URL, ext: String, attempt: Int, suffix: String = "") -> URL {
        let known = UTType(filenameExtension: source.pathExtension)?.isDynamic == false
        let stem = (known ? source.deletingPathExtension() : source).lastPathComponent + suffix
        let name = attempt == 1 ? "\(stem).\(ext)" : "\(stem) \(attempt).\(ext)"
        return source.deletingLastPathComponent().appendingPathComponent(name)
    }
}

public enum SkipReason: Equatable, Sendable, CustomStringConvertible {
    case notImage
    case unreadable
    case missing
    case already(ImageFormat)
    case alreadyPDF
    case locked
    case noText
    /// Past the combined PDF's page cap.
    case pageLimit
    /// The container won't open (MKV, WebM, AVI, garbage) or can't be timed.
    case notSupported
    case codec
    case drm
    case noVideo
    case noAudio
    case alreadyAV(AVTarget)

    public var description: String {
        switch self {
        case .notImage: "not an image"
        case .unreadable: "can't read"
        case .missing: "file not found"
        case .already(let format): "already a \(format.rawValue), nothing to do"
        case .alreadyPDF: "already a PDF, nothing to do"
        case .locked: "password protected"
        case .noText: "no text found"
        case .pageLimit: "page limit"
        case .notSupported: "not supported by macOS"
        case .codec: "codec not supported"
        case .drm: "DRM protected"
        case .noVideo: "no video"
        case .noAudio: "no audio"
        case .alreadyAV(.hevc): "already HEVC, nothing to do"
        case .alreadyAV(let target): "already \(target == .mp4 || target == .m4a ? "an" : "a") \(target.rawValue), nothing to do"
        }
    }
}

/// Why a source is skipped for `target`, or nil when it should be converted.
public func skipReason(sourceType: UTType?, imageCount: Int, target: ImageFormat) -> SkipReason? {
    guard let sourceType, sourceType.conforms(to: .image), imageCount > 0 else { return .notImage }
    return sourceType.conforms(to: target.utType) ? .already(target) : nil
}
