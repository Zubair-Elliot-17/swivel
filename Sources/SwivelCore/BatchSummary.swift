import AVFoundation
import Foundation

/// Result of converting one dropped file.
public enum Outcome: Equatable, Sendable {
    /// A PDF source gives one output per page; every source of a combined PDF carries the same output.
    /// `complete` is false when only part of the source made it out (extra frames, page or pixel caps, an AV track, channels or rate dropped).
    case converted(source: URL, outputs: [URL], complete: Bool = true)
    /// A PDF or TIFF that stopped part-way; what was written stays on disk. Never trashed.
    case stopped(source: URL, outputs: [URL], reason: String)
    case skipped(source: URL, SkipReason)
    /// `reason` is short for the menu; `detail` is the full error text for the log when it differs.
    case failed(source: URL, reason: String, detail: String? = nil)
}

/// Short menu text for a failure: common write errors by name, anything else cut to 60 characters.
public func menuReason(for error: Error) -> String {
    if error is CancellationError { return "cancelled" }
    let ns = error as NSError
    switch (ns.domain, ns.code) {
    case (NSCocoaErrorDomain, CocoaError.fileWriteNoPermission.rawValue), (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)):
        return "no permission"
    case (NSCocoaErrorDomain, CocoaError.fileWriteOutOfSpace.rawValue), (NSPOSIXErrorDomain, Int(ENOSPC)),
         (AVFoundationErrorDomain, AVError.diskFull.rawValue):
        return "disk full"
    case (NSCocoaErrorDomain, CocoaError.fileWriteVolumeReadOnly.rawValue), (NSPOSIXErrorDomain, Int(EROFS)):
        return "read-only volume"
    default:
        let text = ns.localizedDescription
        return text.count > 60 ? text.prefix(59) + "…" : text
    }
}

/// A file name safe for a menu line: control, format (bidi, zero-width) and separator characters dropped,
/// except ZWNJ/ZWJ, which join emoji and shape scripts; nothing visible left reads "file".
public func menuName(_ s: String) -> String {
    let joiners: Set<Unicode.Scalar> = ["\u{200C}", "\u{200D}"]
    let kept = s.unicodeScalars.filter {
        if joiners.contains($0) { return true }
        switch $0.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: return false
        default: return true
        }
    }
    return kept.allSatisfy(joiners.contains) ? "file" : String(String.UnicodeScalarView(kept))
}

/// Menu text while a batch runs, e.g. "Converting clip.mov 42% (2 of 5)"; the fraction is clamped and NaN reads 0%.
public func progressLine(name: String, fraction: Double, index: Int, total: Int) -> String {
    let f = fraction.isNaN ? 0 : min(max(fraction, 0), 1)
    let percent = Int(exactly: (f * 100).rounded(.down)) ?? 0
    return "Converting \(menuName(name)) \(percent)% (\(index) of \(total))"
}

/// The Last line after a progress update: `running` is the newest drop still converting; it never replaces "Cancelling…".
public func lineAfterProgress(_ line: String, cancelling: Bool, running: Bool, last: String) -> String {
    running && !cancelling ? line : last
}

/// One-line menu text for a batch; names files only, never full paths.
public struct BatchSummary {
    public let outputs: [URL]
    public let converted: Int, skipped: Int, failed: Int
    public let menuLine: String
    /// Something failed, was skipped or partial, stayed out of the Trash, or nothing converted; a cancel alone doesn't count.
    public let needsAttention: Bool

    /// `notTrashed` sources that should have gone to the Trash but stayed add " (N not moved to Trash)".
    public init(_ outcomes: [Outcome], notTrashed: Int = 0) {
        var outputs: [URL] = [], skips: [SkipReason] = [], failure: (URL, String)?, stopped: (URL, String)?, failed = 0, converted = 0, partial = 0, cancelled = 0
        for outcome in outcomes {
            switch outcome {
            case .converted(_, let urls, let complete):
                converted += 1
                if !complete { partial += 1 }
                // De-duplicated in first-seen order, so Reveal selects a combined PDF once.
                for url in urls where !outputs.contains(url) { outputs.append(url) }
            case .stopped(_, let urls, "cancelled"):
                failed += 1
                cancelled += 1
                outputs += urls
            case .stopped(let source, let urls, let reason):
                converted += 1
                partial += 1
                outputs += urls
                if stopped == nil { stopped = (source, reason) }
            case .skipped(_, let reason): skips.append(reason)
            case .failed(_, "cancelled", _):
                failed += 1
                cancelled += 1
            case .failed(let source, let reason, _):
                failed += 1
                if failure == nil { failure = (source, reason) }
            }
        }
        self.outputs = outputs
        self.converted = converted
        skipped = skips.count
        self.failed = failed

        let total = outcomes.count
        needsAttention = failed > cancelled || !skips.isEmpty || partial > 0 || notTrashed > 0 || (converted == 0 && cancelled == 0)
        // One reason speaks for all skips only when they share it.
        let shared = skips.first.flatMap { first in skips.allSatisfy { $0 == first } ? ": \(first)" : nil } ?? ""
        let notes = (skips.isEmpty ? "" : ", \(skips.count) skipped\(shared)") + (partial > 0 ? ", \(partial) partial" : "")
        let trashNote = notTrashed > 0 ? " (\(notTrashed) not moved to Trash)" : ""
        let line: String
        if let (source, reason) = failure {
            line = "Failed: \(menuName(source.lastPathComponent)): \(menuName(reason)) (\(converted) of \(total) converted\(notes))"
        } else if let (source, reason) = stopped {
            line = "Partial: \(menuName(source.lastPathComponent)): \(menuName(reason)) (\(converted) of \(total) converted\(notes))"
        } else if cancelled > 0 {
            line = "Cancelled (\(converted) of \(total) converted\(notes))"
        } else if let last = outputs.last {
            line = "Last: \(menuName(last.lastPathComponent)) (\(converted) of \(total)\(notes))"
        } else if !skips.isEmpty {
            line = "Skipped \(total) of \(total)\(shared)"
        } else {
            line = "Last: none"
        }
        menuLine = line + trashNote
    }
}
