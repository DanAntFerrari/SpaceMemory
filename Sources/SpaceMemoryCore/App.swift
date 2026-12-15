import AppKit
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let manager = WindowManager()
    private let displayMenu = DisplayMenu()
    private let shortcut = ShortcutController()
    private var toggleItem: NSMenuItem?
    private var statusItem: NSStatusItem?
    private var statusLine: NSMenuItem?
    private var signalSources: [DispatchSourceSignal] = []
    private var managerStarted = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        quitOtherCopies()
        setUpMenu()
        handleTerminationSignals()

        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(prompt)
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        waitForPermissions()
    }

    private func quitOtherCopies() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != ownPID }
        others.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(2)
        while others.contains(where: { !$0.isTerminated }) && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private func waitForPermissions() {
        let accessibility = AXIsProcessTrusted()
        let screen = CGPreflightScreenCaptureAccess()
        statusLine?.title = "Accessibility: \(accessibility ? "on" : "NEEDED")  Screen Recording: \(screen ? "on" : "NEEDED")"
        Log.write("permissions: accessibility=\(accessibility) screen=\(screen)")
        guard accessibility, screen else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.waitForPermissions() }
            return
        }
        guard !managerStarted else { return }
        managerStarted = true
        guard manager.start() else {
            Log.write("start: could not create the event tap")
            statusLine?.title = "Could not create the event tap"
            return
        }
        statusLine?.title = "Running. Drag a window to a side, or shake one."
        shortcut.onPressed = { [weak self] in self?.manager.toggleFullView() }
        shortcut.onChanged = { [weak self] in self?.updateToggleItem() }
        shortcut.onSwitcherPressed = { [weak self] in self?.manager.switcherPressed() }
        manager.onFocusModeChanged = { [weak self] active in self?.shortcut.setSwitcherEnabled(active) }
        shortcut.start()
        updateToggleItem()
        Log.write("start: running")
        runRequestedChecks()
    }

    private func runRequestedChecks() {
        let args = CommandLine.arguments
        func names(after flag: String) -> [String]? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1].split(separator: ",").map(String.init)
        }
        if let raw = names(after: "--resume-focus-window")?.first, let id = CGWindowID(raw) {
            manager.resumeFocus(id)
            if args.contains("--check-trio") { Task { @MainActor in await manager.checkTrio(id) } }
        }
        let gestureApps = names(after: "--check-gestures")
        let fullViewApps = names(after: "--check-fullview")
        let shortcutPhase = names(after: "--check-shortcut")?.first
        let switchingApps = names(after: "--check-switching")
        let dragApps = names(after: "--check-drag")
        let checksDroppedCard = args.contains("--check-dropped-card")
        guard gestureApps != nil || fullViewApps != nil || shortcutPhase != nil
                || switchingApps != nil || dragApps != nil || checksDroppedCard else { return }
        Task { @MainActor in
            if let gestureApps { await Checks.runGestureChecks(manager: manager, appNames: gestureApps) }
            if let fullViewApps { await Checks.runFullViewChecks(manager: manager, appNames: fullViewApps) }
            if let switchingApps { await Checks.runSwitchingChecks(manager: manager, appNames: switchingApps) }
            if checksDroppedCard { await Checks.runDroppedCardChecks(manager: manager) }
            if let dragApps { await Checks.runContentDragChecks(manager: manager, appNames: dragApps) }
            if let shortcutPhase {
                // Stops the shortcut from moving windows during this check.
                shortcut.onPressed = nil
                await Checks.runShortcutChecks(controller: shortcut, phase: shortcutPhase)
            }
            if args.contains("--quit-after-checks") { NSApp.terminate(nil) }
        }
    }

    private func setUpMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "rectangle.split.3x1", accessibilityDescription: "SpaceMemory")
        let menu = NSMenu()
        let status = NSMenuItem(title: "Starting…", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())
        let toggle = NSMenuItem(title: "", action: #selector(toggleFullView), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)
        toggleItem = toggle
        updateToggleItem()
        let split = menu.addItem(withTitle: "Affianca al clic su un’anteprima", action: #selector(toggleSplit(_:)), keyEquivalent: "")
        split.target = self
        split.state = manager.splitOnClick ? .on : .off
        let displays = menu.addItem(withTitle: displayMenu.root.title, action: nil, keyEquivalent: "")
        displays.submenu = displayMenu.root
        displayMenu.orderChanged = { [weak self] in self?.manager.reorderCards() }
        displayMenu.changed = { [weak self] in self?.manager.applyDisplaySettings() }
        let change = NSMenuItem(title: "Change Shortcut…", action: #selector(changeShortcut), keyEquivalent: "")
        change.target = self
        menu.addItem(change)
        menu.addItem(.separator())
        let note = NSMenuItem(title: "Anteprime visibili anche in condivisione", action: nil, keyEquivalent: "")
        note.isEnabled = false
        menu.addItem(note)
        for service in ChatService.allCases {
            guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: service.rawValue) != nil ||
                  !NSRunningApplication.runningApplications(withBundleIdentifier: service.rawValue).isEmpty else { continue }
            let name = service == .telegramDesktop ? "Telegram Desktop" : service.name
            let options = ChatOptions.load(service)
            let submenu = NSMenu(title: name)
            menu.addItem(withTitle: name, action: nil, keyEquivalent: "").submenu = submenu
            let preview = service == .whatsapp ? "Anteprime a rotazione · non lette" : "Anteprime a rotazione · recenti"
            for (tag, text) in ["Mostra conteggio", preview].enumerated() {
                let option = NSMenuItem(title: text, action: #selector(toggleChatOption(_:)), keyEquivalent: "")
                option.target = self
                option.representedObject = service.rawValue
                option.tag = tag
                option.state = (tag == 0 ? options.counts : options.previews) ? .on : .off
                submenu.addItem(option)
            }
        }
        menu.addItem(.separator())
        let restore = NSMenuItem(title: "Restore All Windows", action: #selector(restoreAll), keyEquivalent: "r")
        restore.target = self
        menu.addItem(restore)
        menu.addItem(NSMenuItem(title: "Quit SpaceMemory", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item
        statusLine = status
    }

    @objc private func toggleSplit(_ item: NSMenuItem) {
        manager.splitOnClick.toggle()
        item.state = manager.splitOnClick ? .on : .off
    }

    @objc private func toggleChatOption(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, let service = ChatService(rawValue: id) else { return }
        item.state = item.state == .on ? .off : .on
        var options = ChatOptions.load(service)
        if item.tag == 0 { options.counts = item.state == .on }
        else { options.previews = item.state == .on }
        manager.setChatOptions(service, options: options)
    }

    @objc private func restoreAll() { manager.restoreEverything() }
    @objc private func toggleFullView() { manager.toggleFullView() }
    @objc private func changeShortcut() { shortcut.showRecorder() }

    private func updateToggleItem() {
        toggleItem?.title = "Focused / Full View (\(shortcut.current.displayName))"
    }

    private func handleTerminationSignals() {
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        manager.restoreEverything()
        Log.write("quit: windows restored")
    }
}

/// Entry point, called by the launcher in the app bundle.
@_cdecl("spacememory_run")
public func spacememoryRun() {
    let app = NSApplication.shared
    // NSApplication only holds its delegate weakly.
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
