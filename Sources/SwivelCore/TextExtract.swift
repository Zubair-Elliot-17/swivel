import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

extension Converter {
    /// `<stem>.txt` from an image (OCR of every TIFF frame, else the primary one) or a PDF (text layer per page, else OCR at 300 dpi
    /// within `maxPixels` rendered in all). At most `maxPages` pages or frames.
    public static func extractText(_ source: URL, maxPages: Int = 100, maxPixels: Int = pixelBudget) async -> Outcome {
        var pages: [String] = [], spent = 0
        var stopped: String?  // why a later TIFF frame ended the read
        let total: Int  // pages or frames in the source
        do {
            if isPDF(source) {
                let doc: PDFDocument
                switch openPDF(source) {
                case .success(let opened): doc = opened
                case .failure(let failure): return failure.outcome
                }
                total = doc.pageCount
                if doc.pageCount > maxPages {
                    let file = source.lastPathComponent
                    convertLog.info("\(file, privacy: .private): \(pagesSkipped(doc.pageCount - maxPages, max: maxPages), privacy: .public)")
                }
                for i in 0..<min(doc.pageCount, maxPages) {
                    try Task.checkCancellation()
                    guard let page = doc.page(at: i) else { throw ConvertError("couldn't read PDF") }
                    var pageText = page.string ?? ""
                    if !hasText(pageText) {
                        guard spend(&spent, try renderSize(page, dpi: 300), max: maxPixels) else {
                            logBudget(source, skipped: min(doc.pageCount, maxPages) - i, max: maxPixels)
                            break
                        }
                        pageText = try await recognize(try render(page, dpi: 300), orientation: .up)
                    }
                    pages.append(pageText.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            } else {
                let src = CGImageSourceCreateWithURL(source as CFURL, nil)
                let type = src.flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
                guard let src, let type, type.conforms(to: .image), CGImageSourceGetCount(src) > 0 else {
                    return skipped(source, .notImage)
                }
                total = CGImageSourceGetCount(src)
                // TIFF frames are scanned pages; other extra frames are animation or variants, so only the primary one is read (Q5).
                let frames = type.conforms(to: .tiff) ? Array(0..<min(total, maxPages)) : [CGImageSourceGetPrimaryImageIndex(src)]
                for i in frames {
                    try Task.checkCancellation()
                    do {
                        guard spend(&spent, try pixelSize(src, at: i), max: maxPixels) else {
                            logBudget(source, skipped: total - i, max: maxPixels)
                            break
                        }
                        guard let image = CGImageSourceCreateImageAtIndex(src, i, nil) else { throw ConvertError("couldn't read image") }
                        let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
                        let orientation = (props?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init) ?? .up
                        pages.append(try await recognize(image, orientation: orientation).trimmingCharacters(in: .whitespacesAndNewlines))
                    } catch where !pages.isEmpty {
                        // The frames already read still make a text file.
                        convertLog.notice("\(source.lastPathComponent, privacy: .private): stopped at frame \(i + 1) of \(total) (\(error.localizedDescription, privacy: .private))")
                        stopped = menuReason(for: error)
                        break
                    }
                }
            }
            try Task.checkCancellation()
            let text = pages.filter { !$0.isEmpty }.joined(separator: "\n\n")
            guard hasText(text) else { return .skipped(source: source, .noText) }
            let output = try claim(Data(text.utf8), source: source, ext: "txt")
            if let stopped { return .stopped(source: source, outputs: [output], reason: stopped) }
            return .converted(source: source, outputs: [output], complete: pages.count == total)
        } catch {
            return failed(source, error)
        }
    }

    /// `extractText` for each URL, 4 at a time like `convertBatch`; keeps input order.
    public static func textBatch(_ urls: [URL], maxInFlight: Int = 4) async -> [Outcome] {
        await window(urls, maxInFlight: maxInFlight) { await extractText($0) }
    }

    private static func hasText(_ text: String) -> Bool {
        text.contains { !$0.isWhitespace }
    }

    /// OCR on a GCD thread: a blocking perform on the cooperative pool deadlocked the full test run under load.
    private static func recognize(_ image: CGImage, orientation: CGImagePropertyOrientation) async throws -> String {
        try await withCheckedThrowingContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(with: Result { try recognizeNow(image, orientation: orientation) }) }
        }
    }

    /// Vision OCR, one line per observation; the request never leaves this call (not Sendable).
    private static func recognizeNow(_ image: CGImage, orientation: CGImagePropertyOrientation) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.revision = VNRecognizeTextRequestRevision3
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image, orientation: orientation).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
