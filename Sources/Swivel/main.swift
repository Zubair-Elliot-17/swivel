import AppKit
import os
import SwivelCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let dragLine = NSMenuItem(title: "Drag: idle", action: nil, keyEquivalent: "")
    private let lastDropLine = NSMenuItem(title: "Last: none", action: nil, keyEquivalent: "")
    private let revealItem = NSMenuItem(title: "Reveal in Finder", action: #selector(reveal), keyEquivalent: "")
    private let cancelItem = NSMenuItem(title: "Cancel conversions", action: #selector(cancelConversions), keyEquivalent: "")
    private let tapLine = NSMenuItem(title: TapStatus.needsAccess.menuLine, action: nil, keyEquivalent: "")
    private let enableTapItem = NSMenuItem(title: "Enable tap in Finder…", action: #selector(enableTap), keyEquivalent: "")
    private var dragMonitor: DragMonitor?
    private var finderTap: FinderTap?
    private var revealTargets: [URL] = []
    private var busy = 0  // batches in flight; overlapping drops keep the icon busy until all finish
    private var drops: [UUID: Task<Void, Never>] = [:]  // running batches, for Cancel conversions
    private var dropURLs: [UUID: [URL]] = [:]  // what each running batch uses, so trashing skips a file another drop holds
    private var lineOwner: UUID?  // the newest drop; only it writes the Last line and Reveal
    private var cancelling = false  // after Cancel conversions, until all batches end or a new drop starts
    private var warning = false  // a drop had a problem; cleared when the menu opens or a new drop starts
    private let notice = NoticePanel()
    private var qaMode = false
    private let defaults = AppDefaults.make(environment: ProcessInfo.processInfo.environment)
    private lazy var settings = SettingsWindow(defaults: defaults)
    private let loginItem = LoginItem()
    private let qa = ProcessInfo.processInfo.environment["SWIVEL_QA"] == "1"
    private let translocated = Launch.isTranslocated(Bundle.main.bundlePath)
    private lazy var welcome = WelcomeWindow(
        defaults: defaults, model: WelcomeModel(translocated: translocated, loginDisabled: translocated))

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        cancelItem.target = self
        updateIcon()

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(dragLine)
        menu.addItem(lastDropLine)
        revealItem.target = self
        revealItem.isEnabled = false
        menu.addItem(revealItem)
        menu.addItem(cancelItem)
        menu.addItem(.separator())
        menu.addItem(tapLine)
        enableTapItem.target = self
        menu.addItem(enableTapItem)
        menu.addItem(.separator())
        let welcomeItem = NSMenuItem(title: "Welcome…", action: #selector(openWelcome), keyEquivalent: "")
        welcomeItem.target = self
        menu.addItem(welcomeItem)
        let aboutItem = NSMenuItem(title: "About Swivel", action: #selector(about), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)
        loginItem.disabled = translocated
        menu.addItem(loginItem.menuItem)
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(NSMenuItem(title: "Quit Swivel", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.delegate = self
        statusItem.menu = menu
        NSApp.mainMenu = mainMenu()

        let wheel = WheelPanel(defaults: defaults, onRefuse: { [notice] in
            log.notice("refused: nothing in the drag or selection can convert")
            notice.show($0)
        }) { [weak self] name, urls in self?.drop(name, urls) }
        let dragMonitor = DragMonitor(
            defaults: defaults,
            onState: { [dragLine] in dragLine.title = "Drag: \($0)" },
            onLive: { _ = wheel.hideClickMode() },
            onTrigger: { wheel.show(at: $0) },
            onEnd: { wheel.dragEnded() }
        )
        self.dragMonitor = dragMonitor

        // Tap path: the click wheel converts through the same drop(_:_:) as a drag.
        let finderTap = FinderTap(defaults: defaults)
        finderTap.isDragLive = { dragMonitor.isLive }
        finderTap.dismissWheel = { wheel.hideClickMode() }
        finderTap.onTap = { wheel.showForClick(at: $0, urls: $1) }
        welcome.model.enableTap = { finderTap.enable() }
        welcome.bindLogin(loginItem)
        finderTap.onStatus = { [tapLine, enableTapItem, welcome] status in
            tapLine.title = status.menuLine
            welcome.model.tapLine = status.menuLine
            // ready and nothingSelected mean access is granted, so there is nothing to enable.
            enableTapItem.isEnabled = status != .ready && status != .nothingSelected
        }
        finderTap.refresh()
        self.finderTap = finderTap

        // QA entry point for scripts/qa.sh: SWIVEL_QA=1 Swivel --qa-drop <slice> <path>... runs one drop, prints the menu line, quits.
        let args = CommandLine.arguments
        if qa, args.count > 2, args[1] == "--qa-drop" {
            qaMode = true
            drop(args[2], args.dropFirst(3).map { URL(fileURLWithPath: $0) })
            if busy == 0 { NSApp.terminate(nil) }  // unknown slice: nothing started
        } else if Launch.welcomeAtLaunch(defaults, qa: qa, translocated: translocated) {
            openWelcome()
        }
    }

    /// Opening Swivel again while it runs shows the welcome window (the menu-bar icon can hide behind the notch).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openWelcome()
        return false
    }

    /// Key equivalents need a main menu: Cmd-, opens Settings and Cmd-W closes it while it is key.
    private func mainMenu() -> NSMenu {
        let appMenu = NSMenu()
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        let main = NSMenu()
        main.addItem(appItem)
        return main
    }

    func menuWillOpen(_ menu: NSMenu) {
        loginItem.refresh()  // the user can change it in System Settings at any time
        finderTap?.refresh()
        warning = false
        updateIcon()
    }

    @objc private func openWelcome() {
        welcome.show(loginOn: loginItem.isOn)
    }

    @objc private func openSettings() {
        settings.show()
    }

    /// The standard panel reads the version, Credits.rtf and the copyright from the bundle.
    @objc private func about() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    @objc private func enableTap() {
        finderTap?.enable()
    }

    private func drop(_ slice: String, _ urls: [URL]) {
        let paths = urls.map(\.path)
        log.notice("drop slice=\(slice, privacy: .public) urls=\(paths.joined(separator: ", "), privacy: .private)")
        let id = UUID()
        let job: @Sendable () async -> [Outcome]
        switch (ImageFormat(rawValue: slice), AVTarget(rawValue: slice), slice) {
        case (let format?, _, _):
            let quality = QualitySetting.read(defaults)  // once per drop, so a batch never mixes qualities
            job = { await Converter.convertBatch(urls, to: format, quality: quality) }
        case (nil, let target?, _):
            let shown = OSAllocatedUnfairLock(initialState: "")  // last line posted, so only a new whole percent hops to main
            job = { [weak self] in
                await Converter.avBatch(urls, to: target) { url, fraction in
                    let index = (urls.firstIndex(of: url) ?? 0) + 1
                    let line = progressLine(name: url.lastPathComponent, fraction: fraction, index: index, total: urls.count)
                    guard shown.withLock({ last in
                        if last == line { return false }
                        last = line
                        return true
                    }) else { return }
                    Task { @MainActor in self?.showProgress(line, for: id) }
                }
            }
        case (nil, nil, "PDF"): job = { await Converter.makePDF(urls) }
        case (nil, nil, "Text"): job = { await Converter.textBatch(urls) }
        default:
            log.notice("drop on unknown slice \(slice, privacy: .public)")
            return
        }
        let trash = TrashSetting.read(defaults)  // once per drop, like quality
        busy += 1
        cancelling = false
        warning = false
        updateIcon()
        lineOwner = id
        lastDropLine.title = "Converting…"
        revealTargets = []
        revealItem.isEnabled = false
        dropURLs[id] = urls
        drops[id] = Task { @MainActor in
            let outcomes = await job()
            dropURLs[id] = nil
            for outcome in outcomes { logOutcome(outcome) }
            // Still in `drops` here, so Cancel during the trash step stops it.
            let notTrashed = await TrashRun.afterBatch(outcomes, slice: slice, enabled: trash) { self.dropURLs.values.flatMap { $0 } }
            drops[id] = nil  // before the summary, so a late progress hop can't overwrite it
            let summary = BatchSummary(outcomes, notTrashed: notTrashed)
            if lineOwner == id {
                lastDropLine.title = summary.menuLine
                revealTargets = summary.outputs
                revealItem.isEnabled = !revealTargets.isEmpty
            }
            busy -= 1
            if busy == 0 { cancelling = false }
            if summary.needsAttention, !qaMode {
                // Shown for every batch: an older drop's problem never reaches the Last line.
                warning = true
                notice.show(summary.menuLine)
            }
            updateIcon()
            if qaMode {
                print(summary.menuLine)
                NSApp.terminate(nil)
            }
        }
    }

    /// Progress from the owning batch while it runs; once finished it keeps its summary.
    private func showProgress(_ line: String, for id: UUID) {
        lastDropLine.title = lineAfterProgress(line, cancelling: cancelling, running: lineOwner == id && drops[id] != nil, last: lastDropLine.title)
    }

    @objc private func cancelConversions() {
        for task in drops.values { task.cancel() }
        // The newest batch's summary replaces this line; a finished one keeps its summary.
        if let owner = lineOwner, drops[owner] != nil { lastDropLine.title = "Cancelling…" }
        cancelling = true
        updateIcon()
    }

    private func logOutcome(_ outcome: Outcome) {
        switch outcome {
        case .converted(let source, let outputs, _):
            let names = outputs.map(\.lastPathComponent).joined(separator: ", ")
            log.notice("converted \(source.lastPathComponent, privacy: .private) -> \(names, privacy: .private)")
        case .stopped(let source, let outputs, let reason):
            log.notice("stopped \(source.lastPathComponent, privacy: .private) after \(outputs.count) files: \(reason, privacy: .private)")
        case .skipped(let source, let reason):
            let file = source.lastPathComponent
            log.notice("skipped \(file, privacy: .private): \(reason.description, privacy: .public)")
        case .failed(let source, let reason, let detail):
            log.notice("failed \(source.lastPathComponent, privacy: .private): \(detail ?? reason, privacy: .private)")
        }
    }

    private func updateIcon() {
        cancelItem.isEnabled = busy > 0 && !cancelling
        statusItem.button?.image = busy > 0
            ? NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: "Swivel, converting")
            : warning
            ? NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Swivel, the last drop had a problem")
            : NSImage(systemSymbolName: "circle.circle", accessibilityDescription: "Swivel")
    }

    @objc private func reveal() {
        NSWorkspace.shared.activateFileViewerSelecting(revealTargets)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
