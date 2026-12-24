import AppKit
import os
import SwivelCore

let log = Logger(subsystem: "dev.zubair.swivel", category: "drag")

/// Watches other apps' drags via global mouse monitors and the drag pasteboard (no Accessibility).
/// Polls from mouse-down; once the drag carries file URLs, a Shift/Ctrl rising edge is a trigger.
@MainActor
final class DragMonitor {
    private let onState: (String) -> Void
    private let onLive: () -> Void
    private let onTrigger: (NSPoint) -> Void
    private let onEnd: () -> Void
    private let pasteboard = NSPasteboard(name: .drag)
    private let defaults: UserDefaults
    private var keys = TriggerKeys.both  // read at mouse-down, so a change mid-drag waits for the next drag
    private var startCount = 0
    private var timer: Timer?
    private var trigger = DragTrigger(shift: false, control: false)
    private(set) var isLive = false

    init(defaults: UserDefaults, onState: @escaping (String) -> Void, onLive: @escaping () -> Void,
         onTrigger: @escaping (NSPoint) -> Void, onEnd: @escaping () -> Void) {
        self.defaults = defaults
        self.onState = onState
        self.onLive = onLive
        self.onTrigger = onTrigger
        self.onEnd = onEnd
        // Global monitor handlers arrive on the main thread.
        NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            MainActor.assumeIsolated { self?.mouseDown() }
        }
        NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    private func mouseDown() {
        end()
        startCount = pasteboard.changeCount
        // Baseline at mouse-down so Shift held from a multi-select never fires (D2).
        keys = TriggerSetting.read(defaults)
        let flags = CGEventSource.flagsState(.combinedSessionState)
        let down = keys.drag(shift: flags.contains(.maskShift), control: flags.contains(.maskControl))
        trigger = DragTrigger(shift: down.shift, control: down.control)
        // Common mode keeps polling while a run loop is in event tracking.
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func poll() {
        // The drag is over once the left button is up: a drop, a release elsewhere or Esc (D1).
        guard NSEvent.pressedMouseButtons & 1 != 0 else { return end() }
        // Finder bumps changeCount before it writes its types, so re-read every tick once it moved, until live.
        if !isLive, pasteboard.changeCount != startCount {
            // Promise-only drags (Photos, Mail) carry no .fileURL and are ignored (D8).
            if pasteboard.types?.contains(.fileURL) == true {
                isLive = true
                setState("file drag seen")
                onLive()
            }
        }
        let flags = CGEventSource.flagsState(.combinedSessionState)
        let down = keys.drag(shift: flags.contains(.maskShift), control: flags.contains(.maskControl))
        if trigger.tick(shift: down.shift, control: down.control, live: isLive) {
            log.notice("trigger")
            setState("wheel requested")
            onTrigger(NSEvent.mouseLocation)
        }
    }

    private func end() {
        guard let timer else { return }
        timer.invalidate()
        self.timer = nil
        if isLive {
            isLive = false
            onEnd()
        } else if pasteboard.changeCount != startCount, pasteboard.types?.contains(.fileURL) != true {
            setState("non-file drag")
        }
    }

    private func setState(_ state: String) {
        log.notice("drag state: \(state, privacy: .public)")
        onState(state)
    }
}
