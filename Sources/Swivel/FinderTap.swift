import AppKit
import CoreServices
import os
import SwivelCore

private let tapLog = Logger(subsystem: "dev.zubair.swivel", category: "tap")
private let automationPane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!

/// Bare Shift/Ctrl tap with Finder frontmost: reads Finder's selection via Apple events (Automation only).
/// flagsChanged reaches a global monitor without Accessibility on macOS 26 (observed, not documented).
@MainActor
final class FinderTap {
    var isDragLive: () -> Bool = { false }
    /// Hides a click-mode wheel if one is up; returns true so the tap only toggles it off.
    var dismissWheel: () -> Bool = { false }
    var onTap: (NSPoint, [URL]) -> Void = { _, _ in }
    var onStatus: (TapStatus) -> Void = { _ in }
    private(set) var status = TapStatus.needsAccess
    private var fromTap = false  // `status` came from a tap, not from a permission check
    private var detector = TapDetector()
    private let defaults: UserDefaults
    private var checking = false
    // Runs on main: a hung Finder must fail fast (-1712) instead of the 2-minute default AE timeout.
    private lazy var script = NSAppleScript(source: """
        with timeout of 5 seconds
            tell application "Finder" to set s to selection as alias list
        end timeout
        set out to {}
        repeat with a in s
            set end of out to POSIX path of a
        end repeat
        return out
        """)

    init(defaults: UserDefaults) {
        self.defaults = defaults
        NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated { self?.flagsChanged(event) }
        }
    }

    /// Check for the menu line at launch and on every menu open; never prompts and runs off the main thread.
    func refresh() {
        Task {
            let code = await Self.permission(ask: false)
            let new = status.refreshed(permission: code, fromTap: fromTap)
            setStatus(new, fromTap: fromTap && new == status)
        }
    }

    /// Menu item: prompts once; if already denied the system won't ask again, so open the Automation pane.
    func enable() {
        Task {
            let code = await Self.permission(ask: true)
            tapLog.notice("enable: AE permission \(code)")
            setStatus(TapStatus(permission: code), fromTap: false)
            if status == .denied { NSWorkspace.shared.open(automationPane) }
        }
    }

    private func flagsChanged(_ event: NSEvent) {
        let flags = event.modifierFlags
        // Read per event: a disabled trigger key counts as another modifier, so it never taps.
        let keys = TriggerSetting.read(defaults).tap(
            shift: flags.contains(.shift), control: flags.contains(.control),
            other: !flags.intersection([.command, .option, .function]).isEmpty)
        guard let tap = detector.update(shift: keys.shift, control: keys.control, other: keys.other, time: event.timestamp)
        else { return }
        if dismissWheel() { return }
        if let rule = TapRule.rejection(
            held: tap.held, sinceKeyDown: since(.keyDown), sinceLeftDown: since(.leftMouseDown),
            sinceRightDown: since(.rightMouseDown), sinceScroll: since(.scrollWheel),
            buttonsDown: NSEvent.pressedMouseButtons, dragLive: isDragLive(),
            finderFrontmost: Self.finderFrontmost) {
            tapLog.notice("tap rejected: \(rule, privacy: .public) (held \(tap.held, format: .fixed(precision: 3)) s)")
            return
        }
        guard !checking else { return tapLog.notice("tap ignored: check in flight") }
        checking = true
        let point = NSEvent.mouseLocation, tapTime = event.timestamp
        Task {
            defer { checking = false }
            let code = await Self.permission(ask: false)
            guard code == noErr else {
                tapLog.notice("tap: AE permission \(code)")
                return setStatus(TapStatus(permission: code))
            }
            guard let urls = readSelection() else { return }
            setStatus(urls.isEmpty ? .nothingSelected : .ready)
            guard !urls.isEmpty else { return }
            // The check and read can take seconds; drop the wheel if the user moved on meanwhile.
            if let rule = TapRule.lateRejection(
                elapsed: ProcessInfo.processInfo.systemUptime - tapTime, sinceKeyDown: since(.keyDown),
                sinceLeftDown: since(.leftMouseDown), sinceRightDown: since(.rightMouseDown),
                buttonsDown: NSEvent.pressedMouseButtons, finderFrontmost: Self.finderFrontmost) {
                return tapLog.notice("tap dropped: \(rule, privacy: .public) after read")
            }
            tapLog.notice("tap: wheel for \(urls.count) files")
            onTap(point, urls)
        }
    }

    private static var finderFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
    }

    private func since(_ type: CGEventType) -> Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
    }

    /// Finder's selection as file URLs; nil if the script failed (logged).
    private func readSelection() -> [URL]? {
        var error: NSDictionary?
        guard let result = script?.executeAndReturnError(&error) else {
            let code = error?[NSAppleScript.errorNumber] as? Int ?? 0
            tapLog.error("Finder selection failed: \(code) \(error?[NSAppleScript.errorMessage] as? String ?? "", privacy: .private)")
            setStatus(code == 0 ? .noAnswer : TapStatus(permission: Int32(clamping: code)))  // 0: no error number given
            return nil
        }
        guard result.numberOfItems > 0 else { return [] }
        return (1...result.numberOfItems).compactMap { result.atIndex($0)?.stringValue }.map { URL(fileURLWithPath: $0) }
    }

    private func setStatus(_ new: TapStatus, fromTap: Bool = true) {
        status = new
        self.fromTap = fromTap
        onStatus(new)
    }

    /// The header says never call this on the main thread: a prompt can block for a long time.
    private nonisolated static func permission(ask: Bool) async -> OSStatus {
        await Task.detached {
            let finder = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
            return AEDeterminePermissionToAutomateTarget(finder.aeDesc, typeWildCard, typeWildCard, ask)
        }.value
    }
}
