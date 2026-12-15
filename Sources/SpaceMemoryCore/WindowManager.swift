import AppKit

/// A window shown as a preview, either mid-drag or docked.
final class ManagedEntry {
    let window: AXWindow
    let size: CGSize
    let originalOrigin: CGPoint
    let capture: WindowCapture
    let preview: PreviewPanel
    var wantsParked = true
    var dockEdge: Edge?
    var dockScreenFrame: CGRect = .zero
    var fromFocusMode = false
    var slotFrame: CGRect = .zero
    var micro = false
    var placeholder = false
    var projectKey: String?
    var lastUse: TimeInterval = 0
    var dockedAt = ProcessInfo.processInfo.systemUptime
    var idleDeadline = TimeInterval.infinity
    var displayID: NSNumber?
    var aged = false
    var isPresentation = false
    /// The clickable part of the card. In a deck, this is its visible strip.
    var hitRect: CGRect = .zero
    var restingQuality = WindowCapture.Quality.card

    init(window: AXWindow, size: CGSize, originalOrigin: CGPoint, capture: WindowCapture) {
        self.window = window
        self.size = size
        self.originalOrigin = originalOrigin
        self.capture = capture
        preview = PreviewPanel(capture: capture)
    }
}

final class WindowManager {
    private enum Phase {
        case idle
        case pressed(window: AXWindow, frame: CGRect, press: CGPoint)
        case nativeDrag(window: AXWindow, frame: CGRect, grab: CGPoint, capture: WindowCapture)
        case proxyDrag(entry: ManagedEntry, grab: CGPoint)
        case cardPress(entry: ManagedEntry, press: CGPoint)
    }

    private struct PendingCard {
        let window: AXWindow
        let frame: CGRect
        let capture: WindowCapture
        var preferredEdge: Edge?
    }

    private struct FocusSession {
        let id = UUID()
        var visible: CGRect
        var main: AXWindow
        var cardsReady = false
        /// Kept running so the main window has a frame ready and can dock as soon as it's switched away from.
        var mainCapture: WindowCapture?
        var initialDockingDone = false
        var needsCentering = true
        /// The main window's focused frame, set while in full view.
        var frameBeforeFullView: CGRect?
        /// Where each window returns when the session ends.
        var originals: [(window: AXWindow, frame: CGRect)] = []
        var focusedFrames: [CGWindowID: CGRect] = [:]
        var edges: [CGWindowID: Edge] = [:]
        /// Most recent first.
        var recent: [CGWindowID] = []

        mutating func remember(_ window: AXWindow, frame: CGRect) {
            guard !originals.contains(where: { $0.window.id == window.id }) else { return }
            originals.append((window, frame))
        }

        func originalFrame(of id: CGWindowID) -> CGRect? {
            originals.first { $0.window.id == id }?.frame
        }
    }

    private let cardMargin: CGFloat = 10

    private let tap = EventTap()
    private var phase = Phase.idle
    private var shake = ShakeDetector()
    private lazy var parkingMonitor: ParkingMonitor = {
        let monitor = ParkingMonitor()
        monitor.onCheck = { [weak self] ids in self?.checkParking(ids) }
        monitor.onFocus = { [weak self] in self?.followFocus() }
        return monitor
    }()

    // Only reconcile managed background cards in the current Space. Never
    // manufacture coordinates from a failed AX read or force focus changes.
    private func checkParking(_ ids: Set<CGWindowID>) {
        guard let session = focus else { return }
        guard session.initialDockingDone, case .idle = phase, switcher == nil,
              !isContentDragging, NSEvent.pressedMouseButtons == 0 else {
            parkingMonitor.deferChecks(ids)
            return
        }
        guard let app = NSWorkspace.shared.frontmostApplication,
              let visible = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],0)
                  as? [[String:Any]] else { return }
        var frames: [CGWindowID:CGRect] = [:]
        for row in visible {
            guard let id = row[kCGWindowNumber as String] as? CGWindowID,
                  id == session.main.id || ids.contains(id),
                  row[kCGWindowLayer as String] as? Int == 0,
                  let bounds = row[kCGWindowBounds as String] as? [String:CGFloat],
                  let frame = CGRect(dictionaryRepresentation:bounds as CFDictionary) else { continue }
            frames[id] = frame
        }
        guard let anchor = frames[session.main.id], session.visible.intersects(anchor) else { return }
        for card in entries where ids.contains(card.window.id) && card.fromFocusMode &&
                card.dockEdge != nil && card.wantsParked {
            if card === hovered {
                parkingMonitor.deferChecks([card.window.id])
                continue
            }
            let win = card.window
            guard win.id != session.main.id,
                  let frame = frames[win.id], session.visible.intersection(frame).width > 8,
                  !Screens.isParked(frame.origin) else { continue }
            // A focused document can have parked siblings in the same process.
            if win.pid == app.processIdentifier {
                guard win.pid == session.main.pid,
                      AXWindow.focused(ofPID: win.pid)?.id == session.main.id else { continue }
            }
            guard let origin = win.origin,
                  abs(origin.x-frame.minX) < 2, abs(origin.y-frame.minY) < 2,
                  win.isStandard, !win.isFullScreen else { continue }
            Log.write("parking: drift id=\(win.id) x=\(Int(origin.x)) y=\(Int(origin.y))")
            guard !UserDefaults.standard.bool(forKey:"SpaceMemory.observeOnly"),
                  NSEvent.pressedMouseButtons == 0,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
                  parkingMonitor.allowRepair(win.id) else { continue }
            parkingMonitor.noteCommand(win.id, "repair")
            if !win.setOrigin(Screens.parkingOrigin) { Log.write("parking: repair refused id=\(win.id)") }
        }
    }

    private(set) var entries: [ManagedEntry] = [] {
        didSet { if focus != nil { parkingMonitor.sync(main:focus?.main,cards:entries) } }
    }
    private var focus: FocusSession? {
        didSet {
            if oldValue?.main.id != focus?.main.id { parkingMonitor.sync(main:focus?.main,cards:entries) }
            if (oldValue == nil) != (focus == nil) { onFocusModeChanged?(focus != nil) }
        }
    }
    var onFocusModeChanged: ((Bool) -> Void)?
    /// Set while ⌥ is held after ⌥Tab.
    private var switcher: (candidates: [ManagedEntry], index: Int, timer: Timer)?
    /// Clicking the desktop activates Finder, which must not promote a Finder window.
    private var lastDesktopPress: TimeInterval = 0
    private var ignoredFocusID: CGWindowID?
    /// True while dragging a file, text or image, as opposed to a window or card.
    private(set) var isContentDragging = false
    private var dragPasteboardCount = 0
    private var heldCard: ManagedEntry?
    private var heldCardSince: TimeInterval = 0
    /// Off after a held card opens, until the cursor leaves the cards.
    private var holdArmed = true
    /// Applied on mouse release, since a window can't be resized mid-drag.
    private var pendingMainRestore: (window: AXWindow, frame: CGRect)?
    private var hovered: ManagedEntry?
    private var lastShakeTime: TimeInterval = 0
    private var columnWidths: [String: CGFloat] = [:]
    private var readingBadge = false
    private var chatOptions = Dictionary(uniqueKeysWithValues: ChatService.allCases.map { ($0, ChatOptions.load($0)) })
    private var pendingRefresh = false
    private var ticks = 0
    private var columnTimer: Timer?

    var dockedCount: Int { entries.filter { $0.dockEdge != nil }.count }
    var isFocusMode: Bool { focus != nil }
    var hoveredWindowID: CGWindowID? { hovered?.window.id }
    var isFullView: Bool { focus?.frameBeforeFullView != nil }
    var hiddenColumnCount: Int { Set(entries.filter { $0.dockEdge != nil && !$0.preview.panel.isVisible }.compactMap { columnKey(of: $0) }).count }
    var isColumnRevealed: Bool { dockedCount > 0 && hiddenColumnCount == 0 }
    var focusedMainWindow: AXWindow? { focus?.main }
    var switcherSelectionID: CGWindowID? { switcher.map { $0.candidates[$0.index].window.id } }
    func exitFocus() { endFocus() }

    // Resume only the requested window when relaunching after a local build.
    func resumeFocus(_ id: CGWindowID) {
        guard focus == nil, let window = AXWindow.allOnScreen().first(where: { $0.id == id }),
              let frame = window.frame, !window.isFullScreen else { return }
        window.raise()
        startFocus(main: window, originalFrame: frame)
    }

    func start() -> Bool {
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.applyDisplaySettings(reconnect: true)
        }
        rescueParkedWindows()
        tap.onEvent = { [weak self] kind, point, time in self?.handle(kind, point, time) }
        guard tap.start() else { return false }
        columnTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.columnTick()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if let pid = app?.processIdentifier { self?.applicationActivated(pid) }
        }
        return true
    }

    // Keep the side window out of the card list while both windows are interactive.
    private func workArea(_ screen: CGRect, excluding card: ManagedEntry? = nil, reserve edge: Edge? = nil) -> CGRect {
        let profile = DisplayKind.profile(screen)
        func margin(_ side: Edge) -> CGFloat {
            let cards = entries.filter { $0 !== card && $0.dockEdge == side && $0.dockScreenFrame == screen }
            let visible = cards.filter { !$0.hitRect.isNull && !$0.slotFrame.isEmpty }
            if visible.isEmpty {
                guard edge == side && cards.isEmpty else { return 0 }
                return profile.reservation(screen)
            }
            return visible.map {
                (side == .left ? $0.slotFrame.maxX - screen.minX : screen.maxX - $0.slotFrame.minX) + 8
            }.max() ?? 0
        }
        let left = margin(.left), right = margin(.right)
        return CGRect(x: screen.minX + left, y: screen.minY,
                      width: max(0, screen.width - left - right), height: screen.height)
    }

    private var lastGroupArea: CGRect?
    private func reflowGroup() {
        guard let pair, let a = pair.anchor.frame, let b = pair.card.window.frame else { return }
        let screen = pair.card.dockScreenFrame
        let area = workArea(screen)
        guard area != lastGroupArea else { return }
        let c = stack?.card.window.frame
        let fromLeft = pair.edge == .left
        var oldMin: CGFloat = 300, newMin: CGFloat = 300
        for _ in 0...1 {
            guard let plan = SplitPlacement.plan(area: area, current: screen, fromLeft: fromLeft,
                minimumExisting: oldMin, minimumIncoming: newMin) else { break }
            let full = plan.incoming
            var top = full, bottom = full
            if stack != nil {
                top.size.height = floor((full.height-6)/2)
                bottom.origin.y = top.maxY+6
                bottom.size.height = full.maxY-bottom.minY
            }
            pair.anchor.setFrame(plan.existing)
            pair.card.window.setFrame(top)
            stack?.card.window.setFrame(bottom)
            guard let actual = pair.anchor.frame, let first = pair.card.window.frame else { break }
            let second = stack?.card.window.frame
            let tolerance = area.insetBy(dx: -1, dy: -1)
            if tolerance.contains(actual), tolerance.contains(first), !actual.intersects(first),
               stack == nil || second.map({ tolerance.contains($0) && !actual.intersects($0) && !first.intersects($0) }) == true {
                self.pair = Pair(anchor: pair.anchor, original: pair.original, placed: actual, card: pair.card, edge: pair.edge)
                if let stack { self.stack = Stack(card: stack.card, edge: stack.edge, full: full) }
                lastGroupArea = area
                return
            }
            if actual.width > plan.existing.width { oldMin = actual.width }
            let supportWidth = max(first.width,second?.width ?? 0)
            if supportWidth > full.width { newMin = supportWidth }
        }
        pair.anchor.setFrame(a)
        pair.card.window.setFrame(b)
        if let c { stack?.card.window.setFrame(c) }
        lastGroupArea = area
        Log.write("split: minimum size prevents fitting the revealed sidebar")
    }

    private struct Pair {
        let anchor: AXWindow
        let original: CGRect
        let placed: CGRect
        let card: ManagedEntry
        let edge: Edge
    }
    private struct Stack {
        let card: ManagedEntry
        let edge: Edge
        let full: CGRect
    }
    private var stack: Stack?

    private func returnToEdge(_ item: ManagedEntry, edge: Edge) {
        guard item.window.frame != nil, !item.window.isFullScreen,
              !entries.contains(where: { $0.window.id == item.window.id }) else {
            item.capture.onStopped = nil
            item.capture.stop()
            return
        }
        item.window.setSize(item.size)
        item.capture.updateSize(item.size)
        entries.append(item)
        item.wantsParked = true
        item.capture.onStopped = { [weak self, weak item] in
            if let item { self?.windowDisappeared(item) }
        }
        dock(item, edge: edge, screenFrame: item.dockScreenFrame)
        layOutCards()
        park(item, attempt: 1, started: ProcessInfo.processInfo.systemUptime)
    }

    private func collapseStack(removing id: CGWindowID) {
        guard let stack, let pair else { return }
        self.stack = nil
        let removed = id == stack.card.window.id ? stack.card : pair.card
        removed.capture.onStopped = nil
        removed.capture.stop()
        if removed === pair.card {
            self.pair = Pair(anchor: pair.anchor, original: pair.original, placed: pair.placed,
                             card: stack.card, edge: stack.edge)
        }
        self.pair?.card.window.setFrame(stack.full)
    }

    private func nest(_ item: ManagedEntry) -> Bool {
        guard let pair, let edge = item.dockEdge, stack == nil,
              pair.card.dockScreenFrame == item.dockScreenFrame,
              let area = pair.card.window.frame, let before = item.window.frame,
              let anchor = pair.anchor.frame, !anchor.intersects(area),
              !item.window.isFullScreen, !pair.card.window.isFullScreen,
              area.height >= 486 else { return false }
        let height = floor((area.height - 6) / 2)
        let upper = CGRect(x: area.minX, y: area.minY, width: area.width, height: height)
        let lower = CGRect(x: area.minX, y: upper.maxY + 6, width: area.width, height: area.height-height-6)
        pair.card.window.setFrame(upper)
        item.window.setFrame(lower)
        guard let a = pair.card.window.frame, let b = item.window.frame,
              area.insetBy(dx: -1, dy: -1).contains(a), area.insetBy(dx: -1, dy: -1).contains(b),
              a.maxY <= b.minY, !anchor.intersects(a), !anchor.intersects(b) else {
            pair.card.window.setFrame(area)
            item.window.setFrame(before)
            return false
        }
        item.wantsParked = false
        item.capture.onStopped = nil
        focus?.remember(item.window, frame: CGRect(origin: item.originalOrigin, size: item.size))
        entries.removeAll { $0 === item }
        item.dockEdge = nil
        item.preview.close()
        item.capture.setQuality(.deckCard)
        item.capture.updateSize(b.size)
        stack = Stack(card: item, edge: edge, full: area)
        layOutCards()
        pair.anchor.raise()
        pair.card.window.raise()
        item.window.raise()
        return true
    }

    private var pair: Pair?
    private var missingSince: [CGWindowID: TimeInterval] = [:]
    private func confirmedClosed(_ window: AXWindow) -> Bool {
        guard window.frame == nil else { missingSince[window.id] = nil; return false }
        let now = ProcessInfo.processInfo.systemUptime
        let start = missingSince[window.id] ?? now
        missingSince[window.id] = start
        return now - start > 1.5 && !window.stillListed
    }
    var splitOnClick: Bool {
        get { UserDefaults.standard.bool(forKey: "SpaceMemory.splitOnClick") }
        set {
            UserDefaults.standard.set(newValue, forKey: "SpaceMemory.splitOnClick")
            if !newValue { finishPair() }
        }
    }

    private func finishPair(returnCard: Bool = true, restoreAnchor: Bool = true) {
        guard let pair else { return }
        self.pair = nil
        lastGroupArea = nil
        if let stack {
            self.stack = nil
            returnToEdge(stack.card, edge: stack.edge)
        }
        let item = pair.card
        if restoreAnchor, pair.anchor.frame == pair.placed, !pair.anchor.isFullScreen {
            pair.anchor.setFrame(pair.original)
        }
        if returnCard {
            returnToEdge(item, edge: pair.edge)
            pair.anchor.raise()
        } else {
            item.capture.onStopped = nil
            item.capture.stop()
        }
    }

    private func split(_ item: ManagedEntry) -> Bool {
        let front = NSWorkspace.shared.frontmostApplication.flatMap { AXWindow.focused(ofPID: $0.processIdentifier) }
        let member = front?.id == pair?.card.window.id || front?.id == stack?.card.window.id
        if let pair, focus != nil || member || front?.id == pair.anchor.id {
            if nest(item) { return true }
        }
        let previous = member && front != nil ? pair?.anchor : front
        let replacing = pair != nil && stack == nil && pair?.card.dockScreenFrame == item.dockScreenFrame &&
            (focus != nil || member || front?.id == pair?.anchor.id)
        let retained = replacing ? pair : nil
        if !replacing { finishPair() }
        guard let edge = item.dockEdge, !item.window.isFullScreen,
              focus?.frameBeforeFullView == nil, focus?.cardsReady != false,
              let anchor = retained?.anchor ?? focus?.main ?? previous,
              anchor.id != item.window.id, anchor.isStandard, !anchor.isFullScreen,
              !entries.contains(where: { $0.window.id == anchor.id }),
              let original = anchor.frame, let parked = item.window.frame else { return false }
        let screen = item.dockScreenFrame
        var area = workArea(screen, excluding: item)
        let basis = retained == nil ? original : screen
        guard var plan = SplitPlacement.plan(area: area, current: basis, fromLeft: edge == .left) else { return false }
        func rollback() -> Bool {
            anchor.setFrame(original)
            item.window.setFrame(parked)
            Log.write("split: layout rejected, restoring normal click")
            return false
        }
        for attempt in 0...2 {
            if anchor.frame != plan.existing { anchor.setFrame(plan.existing) }
            item.window.setFrame(plan.incoming)
            guard let a = anchor.frame, let b = item.window.frame else { return rollback() }
            if area.insetBy(dx: -1, dy: -1).contains(a), area.insetBy(dx: -1, dy: -1).contains(b),
               edge == .left ? b.maxX <= a.minX : a.maxX <= b.minX {
                item.wantsParked = false
                item.capture.onStopped = nil
                focus?.remember(item.window, frame: CGRect(origin: item.originalOrigin, size: item.size))
                entries.removeAll { $0 === item }
                item.dockEdge = nil
                item.preview.close()
                item.capture.setQuality(.deckCard)
                item.capture.updateSize(b.size)
                lastGroupArea = area
                pair = Pair(anchor: anchor, original: retained?.original ?? original, placed: a, card: item, edge: edge)
                if let retained { returnToEdge(retained.card, edge: retained.edge) }
                layOutCards()
                anchor.raise()
                item.window.raise()
                Log.write("split: paired on " + edge.rawValue)
                return true
            }
            if testPointer != nil { Log.write("trio: retry " + String(describing: [a,b,area])) }
            let existingMin = a.width > plan.existing.width ? a.width : 300
            let incomingMin = b.width > plan.incoming.width ? b.width : 300
            if attempt == 0, let retry = SplitPlacement.plan(area: area, current: basis, fromLeft: edge == .left,
                    minimumExisting: existingMin, minimumIncoming: incomingMin) {
                plan = retry
            } else if attempt < 2, area != screen, DisplayKind.profile(screen).mode == .hide,
                      let full = SplitPlacement.plan(area: screen, current: basis, fromLeft: edge == .left,
                        minimumExisting: existingMin, minimumIncoming: incomingMin) {
                for other in entries where other.dockScreenFrame == screen {
                    if let key = columnKey(of: other) { columnWidths[key] = 0 }
                }
                layOutCards()
                area = screen
                plan = full
            } else { return rollback() }
        }
        return rollback()
    }

    // MARK: Input

    private func handle(_ kind: EventTap.Kind, _ point: CGPoint, _ time: TimeInterval) {
        switch kind {
        case .down: pressed(at: point)
        case .cardDown: cardPressed(at: point)
        case .dragged: dragged(to: point, time: time)
        case .up:
            released(at: point)
            parkingMonitor.resumeChecks()
        case .moved: cursorMoved(to: point)
        }
    }

    private func pressed(at point: CGPoint) {
        shake.reset()
        setHovered(nil)
        dragPasteboardCount = NSPasteboard(name: .drag).changeCount
        guard let window = AXWindow.at(point), let frame = window.frame,
              !entries.contains(where: { $0.window.id == window.id }) else {
            lastDesktopPress = ProcessInfo.processInfo.systemUptime
            phase = .idle
            return
        }
        phase = .pressed(window: window, frame: frame, press: point)
    }

    private func dragged(to point: CGPoint, time: TimeInterval) {
        if trackContentDrag(at: point, time: time) { return }
        switch phase {
        case .idle:
            break

        case let .pressed(window, frame, press):
            guard let current = window.frame else { return }
            let moved = abs(current.minX - frame.minX) >= 2 || abs(current.minY - frame.minY) >= 2
            guard moved, current.size == frame.size else { return }
            // Started early so a frame is ready when the window reaches a side zone.
            let capture = WindowCapture(windowID: window.id, size: frame.size)
            capture.start()
            let grab = CGPoint(x: press.x - frame.minX, y: press.y - frame.minY)
            phase = .nativeDrag(window: window, frame: frame, grab: grab, capture: capture)
            Log.write("drag: native drag of \(window.appName) window \(window.id)")

        case let .nativeDrag(window, frame, grab, capture):
            if shake.add(point, time: time) {
                shakeTriggered(on: window, frameBeforeDrag: frame)
                lastShakeTime = time
            }
            guard time - lastShakeTime > 0.4, !shake.mightBeShaking(at: time),
                  let screen = Screens.screen(at: point),
                  Zones(screen: screen).shrinkProgress(atX: point.x) > 0 else { return }
            guard capture.hasFrame else { return }
            takeOver(window: window, frame: frame, grab: grab, capture: capture, at: point)

        case let .proxyDrag(entry, grab):
            place(entry, cursor: point, grab: grab)

        case let .cardPress(entry, press):
            guard hypot(point.x - press.x, point.y - press.y) > 5 else { return }
            startDraggingCard(entry, press: press, cursor: point)
        }
    }

    private func released(at point: CGPoint) {
        endContentDrag()
        var finishedDragOfMain = false
        switch phase {
        case .idle, .pressed:
            break
        case let .nativeDrag(window, _, _, capture):
            capture.stop()
            finishedDragOfMain = window.id == focus?.main.id || window.id == pendingMainRestore?.window.id
            // Dragging a full-view window returns it to focused view.
            if window.id == focus?.main.id { focus?.frameBeforeFullView = nil }
        case let .proxyDrag(entry, grab):
            finishProxyDrag(entry, cursor: point, grab: grab)
        case let .cardPress(entry, _):
            if splitOnClick && (split(entry) || pair != nil) { break }
            if focus != nil {
                phase = .idle
                promote(entry.window)
            } else {
                undock(entry)
                restore(entry, to: restoredOrigin(for: entry))
            }
        }
        phase = .idle
        if finishedDragOfMain { settleMainWindow() }
    }

    private func cursorMoved(to point: CGPoint) {
        guard case .idle = phase, switcher == nil else { return }
        setHovered(card(at: point))
    }

    // MARK: Dragging content between windows

    /// Returns true during a content drag. A drag writes to the drag pasteboard; selecting text doesn't.
    private func trackContentDrag(at point: CGPoint, time: TimeInterval) -> Bool {
        switch phase {
        case .idle, .pressed: break
        default: return false
        }
        if !isContentDragging {
            guard NSPasteboard(name: .drag).changeCount != dragPasteboardCount else { return false }
            isContentDragging = true
            holdArmed = true
            entries.forEach { $0.preview.setRefusesDrops(true) }
            Log.write("content drag: started")
        }
        guard switcher == nil else { return true }
        let target = card(at: point)
        if target == nil { holdArmed = true }
        if target !== heldCard {
            heldCard = target
            heldCardSince = time
            setHovered(holdArmed ? target : nil)
        }
        return true
    }

    private func openHeldCard() {
        guard let card = heldCard, holdArmed, focus != nil,
              ProcessInfo.processInfo.systemUptime - heldCardSince >= 0.45 else { return }
        heldCard = nil
        holdArmed = false
        setHovered(nil)
        Log.write("content drag: opening \(card.window.appName) window \(card.window.id)")
        promote(card.window)
    }

    private func endContentDrag() {
        guard isContentDragging else { return }
        isContentDragging = false
        heldCard = nil
        setHovered(nil)
        entries.forEach { $0.preview.setRefusesDrops(false) }
        Log.write("content drag: ended")
    }

    // MARK: Native drag to preview

    private func takeOver(window: AXWindow, frame: CGRect, grab: CGPoint, capture: WindowCapture, at point: CGPoint) {
        // The release may still be queued behind this event.
        guard CGEventSource.buttonState(.combinedSessionState, button: .left) else { return }

        if stack != nil && (window.id == pair?.card.window.id || window.id == stack?.card.window.id) {
            collapseStack(removing: window.id)
        } else if window.id == pair?.card.window.id { finishPair(returnCard: false) }
        if window.id == pair?.anchor.id { finishPair(restoreAnchor: false) }
        let entry = makeEntry(window: window, frame: frame, capture: capture)
        entry.fromFocusMode = focus != nil
        entries.append(entry)
        place(entry, cursor: point, grab: grab)
        entry.preview.show()

        let started = ProcessInfo.processInfo.systemUptime
        tap.takeOverDrag(at: point)
        phase = .proxyDrag(entry: entry, grab: grab)
        Log.write("swap: took over \(window.appName) window \(window.id)")

        // Gives the app time to process the mouse-up before the window moves.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self, weak entry] in
            guard let entry else { return }
            self?.park(entry, attempt: 1, started: started)
        }
    }

    private func makeEntry(window: AXWindow, frame: CGRect, capture: WindowCapture) -> ManagedEntry {
        let entry = ManagedEntry(window: window, size: frame.size, originalOrigin: frame.origin, capture: capture)
        capture.onStopped = { [weak self, weak entry] in
            if let self, let entry { self.windowDisappeared(entry) }
        }
        return entry
    }

    private func park(_ entry: ManagedEntry, attempt: Int, started: TimeInterval) {
        guard entry.wantsParked else { return }
        parkingMonitor.noteCommand(entry.window.id, "park")
        entry.window.setOrigin(Screens.parkingOrigin)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak entry] in
            guard let self, let entry, entry.wantsParked else { return }
            let origin = entry.window.origin ?? .zero
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            if Screens.isParked(origin) {
                Log.write("swap: parked \(entry.window.appName) after \(attempt) attempt(s), \(elapsed) ms")
            } else if attempt < 4 {
                Log.write("swap: \(entry.window.appName) not parked (at \(origin)), retrying")
                self.park(entry, attempt: attempt + 1, started: started)
            } else {
                Log.write("swap: FAILED to park \(entry.window.appName), window at \(origin)")
                if entry.fromFocusMode {
                    entry.wantsParked = false
                    entry.capture.onStopped = nil
                    entry.capture.stop()
                    self.windowDisappeared(entry)
                }
            }
        }
    }

    private func place(_ entry: ManagedEntry, cursor: CGPoint, grab: CGPoint) {
        guard let screen = Screens.screen(at: cursor) else { return }
        let progress = Zones(screen: screen).shrinkProgress(atX: cursor.x)
        let eased = 1 - (1 - progress) * (1 - progress)
        let scale = 1 + (cardScale(for: entry.size) - 1) * eased
        let frame = CGRect(x: cursor.x - grab.x * scale, y: cursor.y - grab.y * scale,
                           width: entry.size.width * scale, height: entry.size.height * scale)
        entry.preview.setFrame(frame)
    }

    private func finishProxyDrag(_ entry: ManagedEntry, cursor: CGPoint, grab: CGPoint) {
        guard let screen = Screens.screen(at: cursor) else { return }
        let zones = Zones(screen: screen)
        if zones.progress(atX: cursor.x) > 0.5 {
            dock(entry, edge: zones.nearestEdge(to: cursor.x), screenFrame: zones.visible)
            layOutCards()
            if focus == nil {
                focusFrontmostWindow()
            } else if entry.window.id == focus?.main.id, let next = switcherCandidates().first(where: { $0 !== entry }) {
                promote(next.window)
            }
        } else if focus != nil, entry.window.id != focus?.main.id {
            promote(entry.window)
        } else {
            let y = max(zones.visible.minY, cursor.y - grab.y)
            restore(entry, to: CGPoint(x: cursor.x - grab.x, y: y))
        }
    }

    // MARK: Cards and decks

    private func dock(_ entry: ManagedEntry, edge: Edge, screenFrame: CGRect) {
        entry.dockEdge = edge
        entry.aged = false
        entry.dockedAt = ProcessInfo.processInfo.systemUptime
        entry.displayID = NSScreen.screens.first { Screens.visibleFrame(of: $0) == screenFrame }?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        let minutes = DisplayKind.profile(screenFrame).minutes
        entry.idleDeadline = minutes == 0 ? .infinity : entry.dockedAt + Double(minutes * 60)
        entry.isPresentation = NSRunningApplication(processIdentifier: entry.window.pid)?.bundleIdentifier?.lowercased() == "com.microsoft.powerpoint"
        if !entry.fromFocusMode || focus?.recent.contains(entry.window.id) == true {
            entry.lastUse = ProcessInfo.processInfo.systemUptime
        }
        entry.dockScreenFrame = screenFrame
        entry.capture.setQuality(.card)
        let title = entry.window.title
        entry.projectKey = SideOrder.projectKey(title)
        entry.preview.setHeader(title: title.isEmpty ? entry.window.appName : title,
                                icon: NSRunningApplication(processIdentifier: entry.window.pid)?.icon)
        entry.preview.showHeader(true)
        if let id = NSRunningApplication(processIdentifier: entry.window.pid)?.bundleIdentifier,
           let service = ChatService(rawValue: id),
           service.accepts(title) {
            entry.preview.useBadge(service)
            entry.preview.updateBadge((chatOptions[service] ?? ChatOptions()).filtered(ChatSnapshot()))
            refreshBadge()
        }
        entry.preview.setRefusesDrops(isContentDragging)
        Log.write("dock: \(entry.window.appName) on \(edge.rawValue) edge")
    }

    private func undock(_ entry: ManagedEntry) {
        entry.dockEdge = nil
        entry.preview.showHeader(false)
        layOutCards()
    }

    func applyDisplaySettings(reconnect: Bool = false) {
        guard let main = NSScreen.main else { return }
        finishPair()
        columnWidths.removeAll()
        for entry in entries where entry.dockEdge != nil {
            if reconnect {
                let key = NSDeviceDescriptionKey("NSScreenNumber")
                let display = NSScreen.screens.first { ($0.deviceDescription[key] as? NSNumber) == entry.displayID } ?? main
                entry.dockScreenFrame = Screens.visibleFrame(of: display)
                entry.displayID = display.deviceDescription[key] as? NSNumber
                if entry.wantsParked && entry.window.origin != Screens.parkingOrigin {
                    entry.window.setOrigin(Screens.parkingOrigin)
                }
            }
            let m = DisplayKind.profile(entry.dockScreenFrame).minutes
            entry.idleDeadline = m == 0 ? .infinity : entry.dockedAt + Double(m * 60)
            entry.aged = entry.idleDeadline <= ProcessInfo.processInfo.systemUptime
        }
        if let frame = focus?.main.frame, let display = Screens.screen(at: CGPoint(x: frame.midX, y: frame.midY)) {
            focus?.visible = Screens.visibleFrame(of: display)
        }
        layOutCards()
        settleMainWindow()
        updateCoveredColumns()
    }

    func reorderCards() {
        setHovered(nil)
        layOutCards()
    }

    private func layOutCards() {
        hovered = nil
        var columns: [String: [ManagedEntry]] = [:]
        var columnOrder: [String] = []
        for entry in entries {
            guard let key = columnKey(of: entry) else { continue }
            if columns[key] == nil { columnOrder.append(key) }
            columns[key, default: []].append(entry)
        }
        for key in columnOrder { layOutColumn(columns[key] ?? [], width: columnWidths[key] ?? cardWidth) }
        updateCardHitAreas()
    }

    private func columnKey(of entry: ManagedEntry) -> String? {
        guard let edge = entry.dockEdge else { return nil }
        let screen = entry.dockScreenFrame
        return "\(edge.rawValue)-\(screen.minX)-\(screen.minY)"
    }

    func setChatOptions(_ service: ChatService, options: ChatOptions) {
        chatOptions[service] = options
        options.save(service)
        for item in entries where item.preview.chatService == service {
            item.preview.updateBadge(options.filtered(ChatSnapshot()))
        }
        layOutCards()
        refreshBadge()
    }

    private func refreshBadge() {
        guard !readingBadge else { pendingRefresh = true; return }
        let services = Set(entries.compactMap { $0.preview.chatService })
        guard !services.isEmpty else { return }
        let enabled = chatOptions
        readingBadge = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let values = Dictionary(uniqueKeysWithValues: services.map { ($0, ChatReader.read($0, previews: enabled[$0]?.previews == true, counts: enabled[$0]?.counts == true)) })
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.readingBadge = false
                if enabled == self.chatOptions {
                    for item in self.entries {
                        if let service = item.preview.chatService, let snapshot = values[service] {
                            item.preview.updateBadge(snapshot)
                        }
                    }
                }
                if self.pendingRefresh {
                    self.pendingRefresh = false
                    self.refreshBadge()
                }
            }
        }
    }

    private func updateCardHitAreas() {
        tap.setCardFrames(entries.filter { $0.dockEdge != nil && !$0.hitRect.isNull }.map(\.hitRect))
    }

    private func layOutColumn(_ column: [ManagedEntry], width: CGFloat, animated: Bool = false) {
        guard let first = column.first, let edge = first.dockEdge else { return }
        let screen = first.dockScreenFrame
        if width == 0 {
            for item in column {
                item.hitRect = .null
                item.preview.close()
            }
            return
        }
        let profile = DisplayKind.profile(screen)
        let order = SideOrder.load().rank(column.map {
            .init(key: $0.projectKey, widget: $0.preview.showsBadge, aged: $0.aged, lastUse: $0.lastUse)
        })
        let sorted = order.indices.map { column[$0] }
        let slots = SideLayout.slots(sorted.map { cardSize(for: $0) }, screen: screen, width: profile.mode == .icons ? 36 : width,
                                     left: edge == .left, recentCount: order.primary, maxColumns: profile.maxColumns(screen))
        for (entry, slot) in zip(sorted, slots) {
            entry.slotFrame = slot.frame
            entry.hitRect = slot.frame
            entry.micro = slot.micro
            entry.preview.setMicro(slot.micro, presentation: entry.isPresentation && !entry.placeholder)
            entry.preview.setPlaceholder(entry.placeholder, micro: slot.micro)
            entry.restingQuality = slot.micro ? .deckCard : .card
            entry.capture.setQuality(entry.restingQuality)
            placeCard(entry, at: slot.frame, animated: animated)
            entry.preview.show()
        }
    }

    private func placeCard(_ entry: ManagedEntry, at frame: CGRect, animated: Bool) {
        if animated {
            entry.preview.setFrame(frame, animated: true)
        } else {
            entry.preview.jump(to: frame)
        }
    }

    // MARK: Adaptive columns

    private func columnTick() {
        if isContentDragging {
            // In case the tap missed the button release.
            guard CGEventSource.buttonState(.combinedSessionState, button: .left) else {
                endContentDrag()
                return
            }
            if switcher == nil {
                openHeldCard()
                followFocus()

            }
            return
        }
        guard case .idle = phase, switcher == nil else { return }
        ticks += 1
        if ticks % 5 == 0, let active = pair {
            if let stack, confirmedClosed(stack.card.window) { collapseStack(removing: stack.card.window.id) }
            else if confirmedClosed(active.card.window) {
                if stack != nil { collapseStack(removing: active.card.window.id) }
                else { finishPair(returnCard: false) }
            }
            else if confirmedClosed(active.anchor) {
                let survivor = active.card.window
                finishPair(returnCard: false, restoreAnchor: false)
                if focus != nil { promote(survivor) }
            }
        }
        let attenuation = DisplayMenu.attenuation
        let subtle = DisplayMenu.subtleHeader
        for item in entries {
            let resting = item.dockEdge != nil && item !== hovered
            item.preview.attenuate(resting ? attenuation : 0, subtle: resting && subtle)
        }
        if ticks % 10 == 0 && hovered == nil {
            for card in entries where card.placeholder && !card.window.stillListed && confirmedClosed(card.window) {
                card.wantsParked = false
                card.capture.stop()
                windowDisappeared(card)
            }
            let recovered = entries.filter { $0.placeholder && $0.capture.hasFrame }
            if !recovered.isEmpty {
                recovered.forEach { $0.placeholder = false }
                layOutCards()
            }
        }
        if ticks % 50 == 0 { refreshBadge() }
        if ticks % 60 == 0 {
            for entry in entries where entry.preview.showsBadge && entry !== hovered { entry.preview.advanceSnippet() }
        }
        // Fallback for missing notifications and updates to the main capture size.
        if let session = focus, ticks % (parkingMonitor.reportsFocus(session.main.pid) ? 10 : 2) == 0 { followFocus() }
        guard dockedCount > 0 else { columnWidths.removeAll(); reflowGroup(); return }
        if ticks % 30 == 0 && hovered == nil {
            let now = ProcessInfo.processInfo.systemUptime
            let stale = entries.filter { $0.dockEdge != nil && !$0.aged && $0.idleDeadline <= now }
            if !stale.isEmpty {
                stale.forEach { $0.aged = true }
                layOutCards()
            }
        }
        if ticks % 3 == 0 && hovered == nil { updateCoveredColumns() }
    }

    private func updateCoveredColumns() {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let front = AXWindow.focused(ofPID: app.processIdentifier), front.isStandard,
              !entries.contains(where: { $0.window.id == front.id }), let frame = front.frame else { return }
        let group = pair.map { [$0.anchor, $0.card.window] + (stack.map { [$0.card.window] } ?? []) } ?? []
        let union = group.compactMap { $0.frame }.reduce(CGRect.null) { $0.union($1) }
        var seen = Set<String>()
        var changed = false
        let pointer = testPointer ?? CGEvent(source: nil)?.location
        for item in entries {
            guard let key = columnKey(of: item), seen.insert(key).inserted else { continue }
            let screen = item.dockScreenFrame
            let grouped = pair?.card.dockScreenFrame == screen
            let occupied = grouped && !union.isNull ? union : frame
            let clearance = item.dockEdge == .left ? occupied.minX - screen.minX : screen.maxX - occupied.maxX
            let profile = DisplayKind.profile(screen)
            let revealed = pointer.map { point in
                let distance = item.dockEdge == .left ? point.x-screen.minX : screen.maxX-point.x
                let threshold: CGFloat = columnWidths[key] == 0 ? 4 : SideLayout.preferredWidth(screen) + 8
                return distance >= 0 && distance <= threshold && point.y >= screen.minY && point.y < screen.maxY
            } ?? false
            let width: CGFloat
            if grouped && profile.mode == .hide {
                width = revealed ? SideLayout.preferredWidth(screen) : 0
            } else {
                width = profile.width(screen, clearance: occupied.intersects(screen) ? clearance : screen.width, revealed: revealed)
            }
            guard width != (columnWidths[key] ?? cardWidth) else { continue }
            changed = true
            columnWidths[key] = width
            layOutColumn(entries.filter { columnKey(of: $0) == key }, width: width, animated: true)
        }
        if changed { updateCardHitAreas() }
        if pair != nil { reflowGroup() }
        else if changed && focus?.initialDockingDone == true { settleMainWindow() }
    }

    private func cardSize(for entry: ManagedEntry) -> CGSize {
        if let service = entry.preview.chatService {
            return chatOptions[service]?.previews == true ? CGSize(width: 240, height: 88) : CGSize(width: 210, height: 54)
        }
        let scale = cardScale(for: entry.size)
        return CGSize(width: entry.size.width * scale, height: entry.size.height * scale)
    }

    private func card(at point: CGPoint) -> ManagedEntry? {
        entries.first { $0.dockEdge != nil && $0.hitRect.contains(point) }
    }

    /// Lifts a card out of its column. Selection uses hit rects, so the lifted card doesn't block its neighbors.
    private func setHovered(_ entry: ManagedEntry?) {
        guard entry !== hovered else { return }
        if let old = hovered, old.dockEdge != nil {
            old.preview.setMicro(old.micro, presentation: old.isPresentation && !old.placeholder)
            old.preview.setPlaceholder(old.placeholder, micro: old.micro)
            old.preview.setFrame(old.slotFrame, animated: true)
            old.capture.setQuality(old.restingQuality)
            entries.filter { $0.dockEdge == old.dockEdge && $0.dockScreenFrame == old.dockScreenFrame }
                .forEach { $0.preview.show() }
        }
        hovered = entry
        parkingMonitor.resumeChecks()
        entry?.preview.attenuate(0)
        guard let entry, let edge = entry.dockEdge else { return }
        if entry.hitRect.isNull, let key = columnKey(of: entry) {
            columnWidths[key] = cardWidth
            layOutColumn(entries.filter { columnKey(of: $0) == key }, width: cardWidth)
            updateCardHitAreas()
        }
        entry.preview.setMicro(false, presentation: entry.isPresentation)
        entry.preview.setPlaceholder(entry.placeholder, micro: false)
        var lifted = entry.slotFrame
        lifted.size = cardSize(for: entry)
        lifted.origin.x = edge == .left ? entry.slotFrame.minX : entry.slotFrame.maxX - lifted.width
        lifted.origin.y = min(lifted.minY, entry.dockScreenFrame.maxY - cardMargin - lifted.height)
        entry.preview.setFrame(lifted, animated: true)
        entry.preview.show()
        entry.capture.setQuality(.card)
    }

    private func cardPressed(at point: CGPoint) {
        setHovered(nil)
        guard let entry = card(at: point) else {
            phase = .idle
            return
        }
        phase = .cardPress(entry: entry, press: point)
    }

    private func startDraggingCard(_ entry: ManagedEntry, press: CGPoint, cursor: CGPoint) {
        let frame = entry.slotFrame
        let grab = CGPoint(x: (press.x - frame.minX) * entry.size.width / frame.width,
                           y: (press.y - frame.minY) * entry.size.height / frame.height)
        undock(entry)
        entry.capture.setQuality(.full)
        entry.preview.show()
        place(entry, cursor: cursor, grab: grab)
        phase = .proxyDrag(entry: entry, grab: grab)
    }

    /// The window's old position, or centered if that was in a side zone.
    private func restoredOrigin(for entry: ManagedEntry) -> CGPoint {
        let center = CGPoint(x: entry.originalOrigin.x + entry.size.width / 2,
                             y: entry.originalOrigin.y + entry.size.height / 2)
        if let screen = Screens.screen(at: center) {
            let zones = Zones(screen: screen)
            if zones.progress(atX: center.x) == 0 { return entry.originalOrigin }
            return CGPoint(x: zones.visible.midX - entry.size.width / 2,
                           y: max(zones.visible.minY, entry.originalOrigin.y))
        }
        return entry.originalOrigin
    }

    private func restore(_ entry: ManagedEntry, to origin: CGPoint) {
        entry.wantsParked = false
        entry.capture.onStopped = nil
        parkingMonitor.noteCommand(entry.window.id, "restore")
        entry.window.setOrigin(origin)
        entry.window.raise()
        entries.removeAll { $0 === entry }
        layOutCards()
        closeAfterRedraw(entry)
        Log.write("restore: \(entry.window.appName) to \(origin)")
    }

    /// Keeps the preview up until the real window has redrawn underneath it.
    private func closeAfterRedraw(_ entry: ManagedEntry, keepingCapture: Bool = false) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            entry.preview.close()
            if !keepingCapture { entry.capture.stop() }
        }
    }

    /// Makes a capture the one kept ready for the main window.
    private func keepReady(_ capture: WindowCapture) {
        focus?.mainCapture = capture
        capture.setQuality(.card)
        capture.onStopped = { [weak self, weak capture] in
            if let self, self.focus?.mainCapture === capture { self.focus?.mainCapture = nil }
        }
    }

    private func windowDisappeared(_ entry: ManagedEntry) {
        if entry.window.stillListed && entry.dockEdge != nil && entry.wantsParked {
            entry.placeholder = true
            entry.capture.onStopped = nil
            layOutCards()
            return
        }
        entry.preview.close()
        entries.removeAll { $0 === entry }
        layOutCards()
        Log.write("card: removed \(entry.window.appName), its window closed")
    }

    private func focusFrontmostWindow() {
        let managed = Set(entries.map(\.window.id))
        AXWindow.allOnScreen().first { !managed.contains($0.id) }?.raise()
    }

    /// Restores a parked window that gains focus, since typing would otherwise go to a hidden window.
    private func applicationActivated(_ pid: pid_t) {
        guard focus == nil else {
            followFocus()
            return
        }
        guard case .idle = phase,
              entries.contains(where: { $0.window.pid == pid && $0.dockEdge != nil }),
              let focused = AXWindow.focused(ofPID: pid),
              let entry = entries.first(where: { $0.window.id == focused.id && $0.dockEdge != nil }) else { return }
        undock(entry)
        restore(entry, to: restoredOrigin(for: entry))
    }

    // MARK: Switching windows

    private var canSwitchNow: Bool {
        if isContentDragging { return true }
        if case .idle = phase { return true }
        return false
    }

    private func followFocus() {
        guard let session = focus, session.cardsReady, switcher == nil, canSwitchNow else { return }
        let current = session.main.frame
        if current == nil && !confirmedClosed(session.main) { return }
        if current != nil { missingSince[session.main.id] = nil }
        if current == nil, let survivor = pair?.card.window {
            finishPair(returnCard: false, restoreAnchor: false)
            promote(survivor)
            return
        }
        if let size = current?.size { session.mainCapture?.updateSize(size) }
        if current == nil, let next = switcherCandidates().first {
            Log.write("switch: main window closed")
            promote(next.window)
            return
        }
        guard let app = NSWorkspace.shared.frontmostApplication,
              let front = AXWindow.focused(ofPID: app.processIdentifier),
              front.id != session.main.id, front.isStandard, !front.isFullScreen else {
            return
        }
        if front.id == pair?.card.window.id || front.id == stack?.card.window.id { return }
        // PowerPoint sometimes focuses a parked sibling while moving another document.
        if let card = entries.first(where: { $0.window.id == front.id }),
           let origin = front.origin, Screens.isParked(origin),
           (front.pid == session.main.pid || ProcessInfo.processInfo.systemUptime - card.dockedAt < 1.5) { return }
        if front.id == ignoredFocusID { return }
        ignoredFocusID = nil
        if app.bundleIdentifier == "com.apple.finder",
           ProcessInfo.processInfo.systemUptime - lastDesktopPress < 0.6 {
            ignoredFocusID = front.id
            return
        }
        promote(front)
    }

    /// Makes a window the main window and docks the previous one.
    private func promote(_ window: AXWindow) {
        guard window.id != pair?.card.window.id, window.id != stack?.card.window.id, focus != nil, window.id != focus?.main.id else { return }
        finishPair()
        guard var session = focus, session.cardsReady, window.id != session.main.id else { return }
        let entry = entries.first { $0.window.id == window.id }
        guard let size = entry?.size ?? window.size else { return }
        if let entry {
            session.remember(window, frame: session.originalFrame(of: window.id)
                             ?? CGRect(origin: entry.originalOrigin, size: entry.size))
        } else if let frame = window.frame {
            session.remember(window, frame: frame)
        }

        let old = session.main
        let oldFrame = old.frame
        let oldCapture = session.mainCapture
        let wasFullView = session.frameBeforeFullView != nil
        if let focused = session.frameBeforeFullView ?? oldFrame { session.focusedFrames[old.id] = focused }
        session.recent.removeAll { $0 == old.id || $0 == window.id }
        session.recent.insert(old.id, at: 0)

        let preferredEdge = entry?.dockEdge
        let target = focusedTarget(size: session.focusedFrames[window.id]?.size ?? size,
                                   visible: session.visible, alsoReserving: preferredEdge)
        session.main = window
        session.needsCentering = false
        session.frameBeforeFullView = wasFullView ? target : nil
        focus = session
        Log.write("switch: \(window.appName) window \(window.id) in, \(old.appName) window \(old.id) out")

        if let entry {
            entry.wantsParked = false
            entry.capture.onStopped = nil
            entries.removeAll { $0 === entry }
            layOutCards()
            closeAfterRedraw(entry, keepingCapture: true)
            keepReady(entry.capture)
        } else {
            let capture = WindowCapture(windowID: window.id, size: size)
            capture.setQuality(.card)
            capture.start()
            keepReady(capture)
        }
        // Docked first, because moving the new window can block on a slow app.
        // A native full-screen window can't be parked.
        if let oldFrame = oldFrame ?? session.originalFrame(of: old.id), old.stillListed, !old.isFullScreen, !entries.contains(where: { $0.window.id == old.id }) {
            let capture = oldCapture ?? WindowCapture(windowID: old.id, size: oldFrame.size)
            capture.onStopped = nil
            capture.updateSize(oldFrame.size)
            if oldCapture == nil {
                capture.setQuality(.card)
                capture.start()
            }
            dockWhenReady([PendingCard(window: old, frame: oldFrame, capture: capture, preferredEdge: preferredEdge)],
                          sessionID: session.id, started: ProcessInfo.processInfo.systemUptime,
                          deadline: Date().addingTimeInterval(3), settlesMain: false)
        } else {
            oldCapture?.stop()
        }
        parkingMonitor.noteCommand(window.id, "promote")
        window.setFrame(wasFullView ? session.visible : target)
        window.raise()

        settleMainWindow()
        updateCoveredColumns()
    }

    /// The horizontal space left between the edge columns.
    private func focusAreaBounds(in visible: CGRect, alsoReserving edge: Edge? = nil) -> (minX: CGFloat, maxX: CGFloat) {
        let area = workArea(visible, reserve: edge)
        return (area.minX,area.maxX)
    }

    private func focusedTarget(size: CGSize, visible: CGRect, alsoReserving edge: Edge?) -> CGRect {
        let (minX, maxX) = focusAreaBounds(in: visible, alsoReserving: edge)
        let width = min(size.width, maxX - minX)
        let height = min(size.height, visible.height)
        return CGRect(x: minX + (maxX - minX - width) / 2, y: visible.minY + (visible.height - height) / 2,
                      width: width, height: height)
    }

    /// Docked windows, most recently used first.
    private func switcherCandidates() -> [ManagedEntry] {
        let docked = entries.filter { $0.dockEdge != nil }
        let recent = focus?.recent ?? []
        let known = recent.compactMap { id in docked.first { $0.window.id == id } }
        return known + docked.reversed().filter { entry in !recent.contains(entry.window.id) }
    }

    /// Selects the last window used, or steps further back if ⌥ is still held.
    func switcherPressed() {
        guard focus?.cardsReady == true, canSwitchNow else { return }
        if var active = switcher {
            active.index = (active.index + 1) % active.candidates.count
            switcher = active
            highlight(active.candidates[active.index])
            return
        }
        let candidates = switcherCandidates()
        guard let first = candidates.first else { return }
        // Hot keys have no release event, so ⌥ is polled.
        let timer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] _ in
            if !CGEventSource.flagsState(.combinedSessionState).contains(.maskAlternate) { self?.finishSwitcher() }
        }
        switcher = (candidates, 0, timer)
        highlight(first)
    }

    private func highlight(_ entry: ManagedEntry) {
        setHovered(entry)
    }

    private func finishSwitcher() {
        defer { parkingMonitor.resumeChecks() }
        guard let active = switcher else { return }
        active.timer.invalidate()
        switcher = nil
        let chosen = active.candidates[active.index]
        setHovered(nil)
        if entries.contains(where: { $0 === chosen }) { promote(chosen.window) }
    }

    // MARK: Focus mode

    /// Starts focus mode if needed, otherwise switches between focused and full view.
    func toggleFullView() {
        finishPair()
        guard var session = focus else {
            guard let app = NSWorkspace.shared.frontmostApplication,
                  let front = AXWindow.focused(ofPID: app.processIdentifier), front.isStandard,
                  !entries.contains(where: { $0.window.id == front.id }),
                  let frame = front.frame else { return }
            startFocus(main: front, originalFrame: frame)
            return
        }
        guard let frame = session.main.frame,
              let screen = Screens.screen(at: CGPoint(x: frame.midX, y: frame.midY)) else { return }
        if let focusedFrame = session.frameBeforeFullView {
            session.frameBeforeFullView = nil
            focus = session
            session.main.setFrame(focusedFrame)
            session.main.raise()
            settleMainWindow()
            Log.write("view: \(session.main.appName) focused")
        } else {
            session.frameBeforeFullView = frame
            focus = session
            session.main.setFrame(Screens.visibleFrame(of: screen))
            session.main.raise()
            Log.write("view: \(session.main.appName) full view")
        }
        updateCoveredColumns()
    }

    private func shakeTriggered(on window: AXWindow, frameBeforeDrag: CGRect) {
        if focus != nil {
            endFocus()
        } else {
            startFocus(main: window, originalFrame: frameBeforeDrag)
        }
    }

    // AX can temporarily return no windows for an entire busy process.
    // Retry only windows present at focus entry, not new documents opened later.
    private func reconcileFocus(_ id: UUID, initialIDs: Set<CGWindowID>, attempt: Int) {
        guard let session = focus, session.id == id else { return }
        if case .idle = phase, session.initialDockingDone, switcher == nil {
            var known = Set(entries.map { $0.window.id })
            known.insert(session.main.id)
            if let pair { known.insert(pair.card.window.id) }
            if let stack { known.insert(stack.card.window.id) }
            let missing = initialIDs.subtracting(known)
            if !missing.isEmpty {
                let extras = AXWindow.allOnScreen().filter { missing.contains($0.id) }
                let list = WindowCapture.listWindows()
                var recovered = 0
                for window in extras {
                    guard let frame = window.frame, session.visible.intersection(frame).width > 8,
                          !window.isFullScreen else { continue }
                    focus?.remember(window, frame: frame)
                    let capture = WindowCapture(windowID: window.id, size: frame.size)
                    capture.setQuality(.deckCard)
                    let entry = makeEntry(window: window, frame: frame, capture: capture)
                    entry.fromFocusMode = true
                    entry.placeholder = true
                    entries.append(entry)
                    let edge: Edge = frame.midX < session.visible.midX ? .left : .right
                    focus?.edges[window.id] = edge
                    dock(entry, edge: edge, screenFrame: session.visible)
                    capture.start(listing: list)
                    park(entry, attempt: 1, started: ProcessInfo.processInfo.systemUptime)
                    recovered += 1
                }
                if recovered > 0 {
                    layOutCards()
                    settleMainWindow()
                    Log.write("audit: recovered " + String(recovered) + " additional windows")
                }
            }
        }
        if attempt < 3 {
            DispatchQueue.main.asyncAfter(deadline: .now()+3) { [weak self] in
                self?.reconcileFocus(id, initialIDs: initialIDs, attempt: attempt+1)
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now()+2) { [weak self] in
                guard let self, self.focus?.id == id else { return }
                let cards = self.entries.filter { $0.dockEdge != nil }
                let parked = cards.filter { $0.window.origin.map(Screens.isParked) == true }
                Log.write("audit: final cards=" + String(cards.count) + " parked=" + String(parked.count))
            }
        }
    }

    private func startFocus(main: AXWindow, originalFrame: CGRect) {
        if let stack {
            stack.card.capture.stop()
            self.stack = nil
        }
        if pair != nil { finishPair(returnCard: false, restoreAnchor: false) }
        guard let screen = Screens.screen(at: CGPoint(x: originalFrame.midX, y: originalFrame.midY)) else { return }
        let visible = Screens.visibleFrame(of: screen)
        var session = FocusSession(visible: visible, main: main)
        session.focusedFrames[main.id] = originalFrame
        focus = session
        let initialIDs = AXWindow.visibleIDs(in: visible)
        DispatchQueue.main.asyncAfter(deadline: .now()+1.5) { [weak self] in
            self?.reconcileFocus(session.id, initialIDs: initialIDs, attempt: 0)
        }
        let listing = WindowCapture.listWindows()
        let mainCapture = WindowCapture(windowID: main.id, size: originalFrame.size)
        mainCapture.setQuality(.card)
        mainCapture.start(listing: listing)
        keepReady(mainCapture)

        let managed = Set(entries.map(\.window.id))
        let others = AXWindow.allOnScreen().compactMap { window -> (window: AXWindow, frame: CGRect)? in
            guard window.id != main.id, !managed.contains(window.id),
                  let frame = window.frame, visible.intersects(frame) else { return nil }
            return (window, frame)
        }
        Log.write("focus: starting with \(main.appName), \(others.count) other window(s)")

        // Reversed so the frontmost window ends up as the top card.
        let pending = others.reversed().map { other -> PendingCard in
            let capture = WindowCapture(windowID: other.window.id, size: other.frame.size)
            capture.setQuality(.card)
            capture.start(listing: listing)
            focus?.remember(other.window, frame: other.frame)
            return PendingCard(window: other.window, frame: other.frame, capture: capture)
        }
        // Remembered last so it's raised last on restore.
        focus?.remember(main, frame: originalFrame)
        Log.write("focus: waiting for \(pending.count) preview(s)")
        dockWhenReady(pending, sessionID: session.id,
                      started: ProcessInfo.processInfo.systemUptime, deadline: Date().addingTimeInterval(3))
    }

    /// Docks each window once its preview has a first frame.
    private func dockWhenReady(_ pending: [PendingCard], sessionID: UUID, started: TimeInterval, deadline: Date,
                               settlesMain: Bool = true) {
        guard let session = focus, session.id == sessionID else {
            pending.forEach { $0.capture.stop() }
            return
        }
        let visible = session.visible
        // The window remains manageable even if ScreenCaptureKit has not produced a frame.
        let expired = Date() >= deadline
        let ready = expired ? pending : pending.filter { $0.capture.hasFrame }
        let waiting = expired ? [] : pending.filter { !$0.capture.hasFrame }
        for item in ready {
            // Quick switching may have promoted it again already.
            if item.window.id == focus?.main.id || item.window.id == pair?.card.window.id ||
                item.window.id == stack?.card.window.id || entries.contains(where: { $0.window.id == item.window.id }) {
                item.capture.stop()
                continue
            }
            let entry = makeEntry(window: item.window, frame: item.frame, capture: item.capture)
            entry.fromFocusMode = true
            entries.append(entry)
            entry.placeholder = !item.capture.hasFrame
            if entry.placeholder { Log.write("focus: icon fallback for window \(item.window.id)") }
            let edge = session.edges[item.window.id] ?? item.preferredEdge
                ?? (item.frame.midX < visible.midX ? .left : .right)
            focus?.edges[item.window.id] = edge
            dock(entry, edge: edge, screenFrame: visible)
            park(entry, attempt: 1, started: started)
        }
        if !ready.isEmpty {
            layOutCards()
        }
        if waiting.isEmpty {
            if settlesMain {
                DispatchQueue.main.asyncAfter(deadline: .now()+3) { [weak self] in
                    guard let self, self.focus?.id == sessionID else { return }
                    let cards = self.entries.filter { $0.dockEdge != nil }
                    let parked = cards.filter { $0.window.origin.map(Screens.isParked) == true }
                    Log.write("audit: cards=" + String(cards.count) + " parked=" + String(parked.count))
                }
            }
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            Log.write("focus: scheduled \(dockedCount) cards in \(elapsed) ms, \(entries.filter { $0.placeholder }.count) placeholders")
            focus?.cardsReady = true
            focus?.initialDockingDone = true
            parkingMonitor.resumeChecks()
            if settlesMain { settleMainWindow() }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.dockWhenReady(waiting, sessionID: sessionID, started: started, deadline: deadline, settlesMain: settlesMain)
        }
    }

    private func endFocus() {
        finishPair()
        guard let session = focus else { return }
        if let active = switcher {
            active.timer.invalidate()
            switcher = nil
        }
        session.mainCapture?.stop()
        focus = nil
        ignoredFocusID = nil
        let returning = entries.filter { $0.fromFocusMode && $0.dockEdge != nil }
        Log.write("focus: ending, \(returning.count) window(s) coming back")
        for entry in returning {
            entry.dockEdge = nil
            entry.wantsParked = false
            entry.capture.onStopped = nil
            entry.preview.showHeader(false)
            entry.preview.show()
            let home = session.originalFrame(of: entry.window.id) ?? CGRect(origin: entry.originalOrigin, size: entry.size)
            entry.preview.setFrame(home, animated: true)
        }
        entries.removeAll { entry in returning.contains { $0 === entry } }
        layOutCards()
        if let frame = session.originalFrame(of: session.main.id) {
            pendingMainRestore = (session.main, frame)
        }
        let others = session.originals.filter { $0.window.id != session.main.id }

        // Previews animate home first, then the real windows replace them in their original order.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            for other in others {
                other.window.setFrame(other.frame)
                other.window.raiseWithoutActivating()
            }
            session.main.raise()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                for entry in returning {
                    entry.preview.close()
                    entry.capture.stop()
                }
            }
        }
        settleMainWindow()
    }

    /// Moves or resizes the main window, unless it's being dragged.
    private func settleMainWindow() {
        if pair != nil { reflowGroup(); return }
        if case .nativeDrag = phase { return }
        if let restore = pendingMainRestore {
            pendingMainRestore = nil
            restore.window.setFrame(restore.frame)
            Log.write("focus: main window back at \(restore.frame)")
        }
        guard let session = focus, session.cardsReady, session.frameBeforeFullView == nil,
              let frame = session.main.frame,
              let screen = Screens.screen(at: CGPoint(x: frame.midX, y: frame.midY)) else { return }

        let visible = Screens.visibleFrame(of: screen)
        if session.needsCentering, session.initialDockingDone {
            focus?.needsCentering = false
            session.main.setFrame(focusedTarget(size: frame.size, visible: visible, alsoReserving: nil))
            Log.write("focus: centered \(session.main.appName) at \(session.main.frame ?? .zero)")
            return
        }
        let (minX, maxX) = focusAreaBounds(in: visible)

        var fitted = frame
        fitted.size.width = min(frame.width, maxX - minX)
        fitted.size.height = min(frame.height, visible.height)
        fitted.origin.x = min(max(frame.minX, minX), maxX - fitted.width)
        fitted.origin.y = min(max(frame.minY, visible.minY), visible.maxY - fitted.height)
        guard fitted != frame else { return }

        session.main.setFrame(fitted)
        Log.write("focus: fitted \(session.main.appName) from \(frame) to \(session.main.frame ?? .zero)")
    }

    // MARK: Recovery

    func restoreEverything() {
        finishPair()
        let session = focus
        session?.mainCapture?.stop()
        focus = nil
        for entry in entries {
            entry.dockEdge = nil
            entry.preview.showHeader(false)
            restore(entry, to: restoredOrigin(for: entry))
        }
        session?.originals.forEach { $0.window.setFrame($0.frame) }
        if let pending = pendingMainRestore {
            pendingMainRestore = nil
            pending.window.setFrame(pending.frame)
        }
    }

    /// Recovers windows left parked by a crash.
    private func rescueParkedWindows() {
        for window in AXWindow.allOnScreen() {
            guard let frame = window.frame, Screens.isParked(frame.origin),
                  let screen = NSScreen.main else { continue }
            let visible = Screens.visibleFrame(of: screen)
            window.setOrigin(CGPoint(x: visible.midX - frame.width / 2, y: visible.minY + 40))
            Log.write("rescue: brought back \(window.appName) window \(window.id)")
        }
    }

    // Opt-in integration check. Use the same click and layout paths without moving the user's mouse.
    private var testPointer: CGPoint?

    @MainActor func checkTrio(_ powerpoint: CGWindowID) async {
        func pause(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
        func trace(_ text: String) { Log.write("trio: " + text) }
        for _ in 0..<90 {
            if focus?.initialDockingDone == true { break }
            await pause(250)
        }
        await pause(2500)
        guard let session = focus, session.main.id == powerpoint, splitOnClick,
              let chat = entries.first(where: { $0.window.appName == "ChatGPT" }),
              let finder = entries.first(where: { $0.window.appName == "Finder" }),
              let chatEdge = chat.dockEdge, let finderEdge = finder.dockEdge else {
            trace("aborted: missing app or focus changed")
            return
        }
        let screen = session.visible
        let mid = CGPoint(x: screen.midX,y:screen.midY)
        let left = CGPoint(x: screen.minX+1,y:screen.midY)
        let right = CGPoint(x: screen.maxX-1,y:screen.midY)
        defer { testPointer = nil; trace("end") }
        func measure(_ step: String) {
            let cards = entries.filter { $0.dockEdge != nil && $0.preview.panel.isVisible }.map { item -> CGRect in
                let r = item.preview.panel.frame
                return CGRect(x:r.minX,y:(NSScreen.screens.first?.frame.height ?? 0)-r.maxY,width:r.width,height:r.height)
            }
            let actual = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],0) as? [[String:Any]] ?? []
            let frames = [session.main,chat.window,finder.window].compactMap { win -> CGRect? in
                guard let row = actual.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == win.id }),
                      let bounds = row[kCGWindowBounds as String] as? [String:CGFloat] else {return nil}
                return CGRect(dictionaryRepresentation:bounds as CFDictionary)
            }
            let visible = frames.filter { $0.minX < screen.maxX-2 && $0.width >= 300 && $0.height >= 240 }
            let overlap = visible.enumerated().contains { i,r in
                visible.prefix(i).contains { $0.intersects(r) } || cards.contains { $0.intersects(r) }
            }
            let ok = visible.count >= 2 && visible.allSatisfy{screen.insetBy(dx:-1,dy:-1).contains($0)} && !overlap
            trace(step + " panels=" + String(cards.count) + " ok=" + String(ok) + " frames=" + String(describing: frames))
        }
        for (item,edge) in [(chat,chatEdge),(finder,finderEdge)] {
            testPointer = edge == .left ? left : right
            updateCoveredColumns()
            await pause(650)
            guard focus?.id == session.id, entries.contains(where: { $0 === item }), !item.hitRect.isNull else {trace("card unavailable");return}
            let point = CGPoint(x:item.hitRect.midX,y:item.hitRect.midY)
            cardPressed(at:point)
            released(at:point)
            await pause(1600)
            measure(item.window.appName)
            for (state,p) in [("hidden",mid),("left",left),("hidden2",mid),("right",right),("hidden3",mid)] {
                guard focus?.id == session.id else { trace("focus changed"); return }
                testPointer = p
                updateCoveredColumns()
                await pause(1650)
                measure(state)
            }
        }

    }
}
