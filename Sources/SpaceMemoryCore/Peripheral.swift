import AppKit

enum Peripheral {
    static func width(clearance: CGFloat) -> CGFloat {
        min(240, max(36, clearance - 12))
    }


}

enum ChatService: String, CaseIterable {
    case whatsapp = "net.whatsapp.WhatsApp"
    case teams = "com.microsoft.teams2"
    case messages = "com.apple.MobileSMS"
    case telegram = "ru.keepcoder.Telegram"
    case telegramDesktop = "org.telegram.desktop"
    case signal = "org.whispersystems.signal-desktop"
    case slack = "com.tinyspeck.slackmacgap"
    case discord = "com.hnc.Discord"

    var name: String {
        switch self {
        case .teams: return "Teams"
        case .whatsapp: return "WhatsApp"
        case .messages: return "Messaggi"
        case .telegram, .telegramDesktop: return "Telegram"
        case .signal: return "Signal"
        case .slack: return "Slack"
        case .discord: return "Discord"
        }
    }

    var dockName: String {
        NSRunningApplication.runningApplications(withBundleIdentifier: rawValue).first?.localizedName ?? name
    }

    func accepts(_ title: String) -> Bool {
        self != .teams || title.localizedCaseInsensitiveContains("chat")
    }

    var palette: (NSColor, NSColor) {
        switch self {
        case .whatsapp, .messages:
            return (NSColor(srgbRed: 0.035, green: 0.19, blue: 0.16, alpha: 1),
                    NSColor(srgbRed: 0.53, green: 0.98, blue: 0.74, alpha: 1))
        case .teams, .discord, .slack:
            return (NSColor(srgbRed: 0.14, green: 0.13, blue: 0.31, alpha: 1),
                    NSColor(srgbRed: 0.78, green: 0.79, blue: 1, alpha: 1))
        default:
            return (NSColor(srgbRed: 0.025, green: 0.15, blue: 0.29, alpha: 1),
                    NSColor(srgbRed: 0.53, green: 0.86, blue: 1, alpha: 1))
        }
    }

}

struct ChatOptions: Equatable {
    var counts = true
    var previews = false

    static func load(_ service: ChatService, defaults: UserDefaults = .standard) -> Self {
        let key = "chat." + service.rawValue
        return Self(counts: defaults.object(forKey: key + ".counts") as? Bool ?? true,
                    previews: defaults.bool(forKey: key + ".previews"))
    }
    func save(_ service: ChatService, defaults: UserDefaults = .standard) {
        let key = "chat." + service.rawValue
        defaults.set(counts, forKey: key + ".counts")
        defaults.set(previews, forKey: key + ".previews")
    }
    func filtered(_ value: ChatSnapshot) -> ChatSnapshot {
        ChatSnapshot(count: counts ? value.count : nil, label: counts ? value.label : "",
                     snippets: previews ? value.snippets : [])
    }
}

struct ChatSnapshot {
    var count: String?
    var label = "Badge non disponibile"
    var snippets: [String] = []
}

enum ChatReader {
    private static func value(_ e: AXUIElement, _ key: String) -> AnyObject? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, key as CFString, &result) == .success else { return nil }
        return result
    }

    private static func items(_ e: AXUIElement, _ key: String = "AXChildren") -> [AXUIElement] {
        value(e, key) as? [AXUIElement] ?? []
    }

    private static func cleaned(_ text: String) -> String {
        text.replacingOccurrences(of: "[\\p{Cf}]", with: "", options: .regularExpression)
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func sidebar(_ text: String) -> String? {
        let s = cleaned(text)
        guard s.range(of: #"^Chats?, *[0-9]+[+]?$"#, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        return String(s.drop(while: { !$0.isNumber }))
    }

    static func unread(_ text: String) -> Int? {
        let s = cleaned(text)
        guard let range = s.range(of: #"(?i)[0-9]+ (messagg(io|i) non lett[oi]|unread messages?)$"#, options: .regularExpression) else { return nil }
        return Int(s[range].prefix(while: { $0.isNumber }))
    }

    static func teamsPreview(_ text: String) -> String? {
        let s = cleaned(text)
        guard s.localizedCaseInsensitiveContains("chat"),
              let r = s.range(of: #"(?i)\b(ultimo messaggio|last message)\b"#, options: .regularExpression) else { return nil }
        let line = s[r.upperBound...].trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : String(line.prefix(110))
    }

    static func dock(_ service: ChatService) -> String? {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier else { return nil }
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.12)
        let dockName = cleaned(service.dockName)
        for list in items(root) {
            for item in items(list) {
                guard let name = value(item, "AXTitle") as? String, cleaned(name) == dockName,
                      let raw = value(item,"AXStatusLabel") as? String else { continue }
                let s = cleaned(raw)
                if s.range(of: #"^[0-9]+[+]?$"#, options: .regularExpression) != nil { return s }
            }
        }
        return nil
    }

    // Restrict extraction to a labelled chat list, never a message history or composer.
    static func isConversationList(_ title: String) -> Bool {
        ["conversazioni", "conversations", "chat", "chats", "elenco chat", "chat list",
         "elenco conversazioni", "conversation list", "direct messages", "messaggi diretti"]
            .contains(cleaned(title).lowercased())
    }

    static func rowPreview(_ raw: String) -> String? {
        let line = cleaned(raw)
        guard line.count > 3, line.contains(",") || line.contains(":") || raw.contains("\n") else { return nil }
        return String(line.prefix(110))
    }

    static func messageUnread(_ raw: String) -> Bool {
        cleaned(raw).range(of: #"^[^,]+, *(non lett[oa]|unread),"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func messagePreview(_ raw: String) -> String? {
        let line = cleaned(raw)
        guard line.filter({ $0 == "," }).count >= 2 else { return nil }
        return rowPreview(line.replacingOccurrences(of: #"(?i), *(non lett[oa]|unread),"#, with: " ·", options: .regularExpression))
    }

    private static func listPreviews(_ root: AXUIElement, messages: Bool, previews: Bool) -> (lines: [String], unread: Int) {
        var unread = 0
        var budget = 380
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        var rows: [String] = []
        func visit(_ node: AXUIElement, _ depth: Int) {
            guard budget > 0, depth < 18, rows.isEmpty else { return }
            if ProcessInfo.processInfo.systemUptime > deadline { budget = 0; return }
            budget -= 1
            guard let role = value(node, "AXRole") as? String,
                  ["AXWindow","AXGroup","AXList","AXTable","AXOutline","AXScrollArea","AXSplitGroup","AXWebArea"].contains(role) else { return }
            let keys = ["AXDescription","AXTitle"]
            if keys.contains(where: { isConversationList(value(node,$0) as? String ?? "") }) {
                for child in items(node).prefix(40) {
                    guard let kind = value(child,"AXRole") as? String,
                          ["AXRow","AXCell","AXStaticText","AXButton","AXGroup"].contains(kind) else { continue }
                    for key in ["AXDescription","AXTitle","AXValue"] {
                        if let raw = value(child,key) as? String, !raw.isEmpty {
                            if messages && messageUnread(raw) { unread += 1 }
                            if previews, rows.count < 6,
                               let line = messages ? messagePreview(raw) : rowPreview(raw),
                               !rows.contains(line) { rows.append(line) }
                            break
                        }
                    }
                    if !messages && rows.count >= 6 { break }
                }
                budget = 0
                return
            }
            for child in items(node).prefix(40) {
                guard rows.isEmpty, budget > 0 else { break }
                visit(child, depth + 1)
            }
        }
        for window in items(root,"AXWindows").prefix(3) { visit(window,0) }
        return (rows, unread)
    }

    static func read(_ service: ChatService, previews: Bool, counts: Bool = true) -> ChatSnapshot {
        guard counts || previews else { return ChatSnapshot(label: "") }
        return ChatOptions(counts: counts, previews: previews).filtered(
            collect(service, previews: previews, counts: counts))
    }

    private static func collect(_ service: ChatService, previews: Bool, counts: Bool) -> ChatSnapshot {
        var result = ChatSnapshot()
        if counts, let n = dock(service) {
            result.count = n
            result.label = service == .teams ? "Attività · Dock" : "Badge · Dock"
        }
        if service != .whatsapp && !previews && (service != .messages || result.count != nil) { return result }
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: service.rawValue).first?.processIdentifier else { return result }
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.12)
        if service != .teams && service != .whatsapp {
            let list = listPreviews(root, messages: service == .messages, previews: previews)
            result.snippets = list.lines
            if result.count == nil && list.unread > 0 {
                result.count = String(list.unread)
                result.label = "Non lette in vista"
            }
            return result
        }
        var budget = 850
        let deadline = ProcessInfo.processInfo.systemUptime + 1.5
        var visibleMessages = 0
        func visit(_ node: AXUIElement, _ depth: Int) {
            guard budget > 0, depth < 25, result.snippets.count < 6,
                  ProcessInfo.processInfo.systemUptime < deadline else { return }
            budget -= 1
            let role = value(node, "AXRole") as? String
            if service == .whatsapp {
                if role == "AXStaticText", depth <= 7,
                   let d = value(node,"AXDescription") as? String, let n = sidebar(d) {
                    result.count = n
                    result.label = n == "1" ? "Chat non letta" : "Chat non lette"
                    if !previews { budget = 0 }
                }
                if role == "AXButton", let d = value(node,"AXDescription") as? String, let n = unread(d) {
                    visibleMessages += n
                    if previews, let raw = value(node,"AXValue") as? String {
                        let line = cleaned(raw)
                        if !line.isEmpty { result.snippets.append(String(line.prefix(110))) }
                    }
                }
                if depth >= 12 { return }
            } else if role == "AXRow", let title = value(node,"AXTitle") as? String,
                      let snippet = teamsPreview(title) {
                result.snippets.append(snippet)
                return
            }
            for child in items(node).prefix(70) {
                if budget == 0 { break }
                visit(child, depth + 1)
            }
        }
        for window in items(root, "AXWindows").prefix(4) { visit(window,0) }
        if result.count == nil && visibleMessages > 0 {
            result.count = String(visibleMessages)
            result.label = "Non letti in vista"
        }
        return result
    }
}

final class MessageTile: NSView {
    var service = ChatService.whatsapp
    var snapshot = ChatSnapshot() { didSet { needsDisplay = true } }
    var index = 0 { didSet { needsDisplay = true } }
    var icon: NSImage?
    override func draw(_ dirtyRect: NSRect) {
        let (background, accent) = service.palette
        background.setFill()
        bounds.fill()
        let w = bounds.width, h = bounds.height
        let wide = w >= 145
        let lines = snapshot.snippets
        let detail = w >= 100 && h >= 54 && !lines.isEmpty
        let y = detail ? h-18 : h/2
        let d: CGFloat = wide ? 28 : 23
        icon?.draw(in: CGRect(x: 6, y: y-d/2, width: d, height: d))
        func label(_ text: String, _ rect: CGRect, _ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor, center: Bool = false) {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            style.alignment = center ? .center : .left
            (text as NSString).draw(in: rect, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight),
                .foregroundColor: color, .paragraphStyle: style])
        }
        let counts = !snapshot.label.isEmpty
        if !counts && !wide {
            label(service.name, CGRect(x: 33, y: y-8, width: w-36, height: 16), 11, .medium, .white)
        }
        if wide {
            label(service.name, CGRect(x: 37, y: counts ? y : y-8, width: counts ? w-86 : w-42, height: 16), 12, .semibold, .white)
            label(snapshot.label, CGRect(x: 37, y: y-14, width: w-84, height: 14), 10, .regular, .white.withAlphaComponent(0.82))
        }
        if counts {
            let badge = (snapshot.count?.count ?? 0) > 4 ? "999+" : snapshot.count ?? "–"
            let font: CGFloat = badge.count > 3 ? 13 : 16
            accent.setFill()
            NSBezierPath(roundedRect: CGRect(x: w-46, y: y-13, width: 40, height: 26), xRadius: 13, yRadius: 13).fill()
            label(badge, CGRect(x: w-46, y: y-font*0.65, width: 40, height: font*1.3), font, .semibold, .black, center: true)
        }
        if detail {
            label(lines[index % lines.count], CGRect(x: 9, y: (h-36)/2-8, width: w-18, height: 16), 12, .regular, .white)
        }
    }
}

struct SideSlot {
    let frame: CGRect
    let micro: Bool
}

enum SideLayout {
    static func preferredWidth(_ screen: CGRect) -> CGFloat {
        min(240, max(134, (screen.width * 0.14).rounded()))
    }

    // Positions measured from the outside edge. Mirror for the right side.
    static func slots(_ sizes: [CGSize], screen: CGRect, width: CGFloat,
                      left: Bool, recentCount: Int, maxColumns: Int = 3) -> [SideSlot] {
        let n = sizes.count
        guard n > 0 else { return [] }
        let h = screen.height - 16
        let w = min(preferredWidth(screen), max(36, width))
        let limit = min(screen.width < 1500 ? 5 : 8, max(1, Int(h / 90)))
        let candidate = min(n, limit, max(1, recentCount))
        let rowsPerRail = max(1, Int(h / 32))
        let needed = (n - candidate + rowsPerRail - 1) / rowsPerRail
        let primary = (maxColumns == 1 && n > candidate) || w < 84 + CGFloat(min(needed, maxColumns - 1) * 36) ? 0 : candidate
        let outer = n - primary
        let desired = max(1, (outer + rowsPerRail - 1) / rowsPerRail)
        let copies = min(max(1, maxColumns - (primary > 0 ? 1 : 0)), desired, max(1, Int((w - (primary == 0 ? 0 : 84)) / 36)))
        let rows = max(1, Int(ceil(CGFloat(outer) / CGFloat(copies))))
        let step = min(46, floor((h+3) / CGFloat(rows)))
        let miniWidth = min(48, max(28, floor((w - (primary == 0 ? 0 : 84)) / CGFloat(copies)) - 4))
        let outerWidth = outer == 0 ? 0 : (miniWidth + 4) * CGFloat(copies)
        let innerWidth = max(84, w - outerWidth)
        let cap = floor((h+6) / CGFloat(max(1,primary))) - 6
        var y = screen.minY + 8
        return sizes.enumerated().map { i, size in
            let mini = i >= primary
            let xOffset: CGFloat
            let top: CGFloat
            let box: CGSize
            if mini {
                let col = (i-primary) / rows
                let row = (i-primary) % rows
                xOffset = 4 + CGFloat(col) * (miniWidth + 4)
                top = screen.minY + 8 + CGFloat(row) * step
                box = CGSize(width: miniWidth, height: min(step-3, miniWidth))
            } else {
                xOffset = 4 + outerWidth
                top = y
                let scaled = (innerWidth * size.height / max(size.width, 1)).rounded()
                box = CGSize(width: innerWidth, height: min(cap, max(54, min(size.height, scaled))))
                y += box.height + 6
            }
            let x = left ? screen.minX + xOffset : screen.maxX - xOffset - box.width
            return SideSlot(frame: CGRect(x: x, y: top, width: box.width, height: box.height), micro: mini)
        }
    }
}

struct DisplayProfile {
    enum Mode: Int, CaseIterable {
        case automatic, icons, visible, hide
        var title: String {
            switch self {
            case .automatic: return "Automatico"
            case .icons: return "Microicone"
            case .visible: return "Anteprime sempre visibili"
            case .hide: return "Nascondi se manca spazio"
            }
        }
    }
    var mode: Mode = .automatic
    var columns = 0
    var minutes = 10

    static func load(_ key: String, from defaults: UserDefaults = .standard) -> Self {
        let values = defaults.dictionary(forKey: key) as? [String:Int] ?? [:]
        let n = values["columns"] ?? 0
        let t = values["minutes"] ?? 10
        return Self(mode: Mode(rawValue: values["mode"] ?? 0) ?? .automatic,
                    columns: (0...3).contains(n) ? n : 0, minutes: [0,5,10,20].contains(t) ? t : 10)
    }

    func save(_ key: String, to defaults: UserDefaults = .standard) {
        defaults.set(["mode": mode.rawValue, "columns": columns, "minutes": minutes], forKey: key)
    }

    func maxColumns(_ screen: CGRect) -> Int {
        columns == 0 ? (screen.width < 1500 ? 2 : 3) : columns
    }

    func reservation(_ screen: CGRect) -> CGFloat {
        switch mode {
        case .icons: return 48
        case .hide: return 0
        default: return SideLayout.preferredWidth(screen) + 12
        }
    }

    func width(_ screen: CGRect, clearance: CGFloat, revealed: Bool) -> CGFloat {
        switch mode {
        case .icons: return 36
        case .visible: return SideLayout.preferredWidth(screen)
        case .hide:
            if revealed { return SideLayout.preferredWidth(screen) }
            if clearance < 96 { return 0 }
        case .automatic: break
        }
        return min(SideLayout.preferredWidth(screen), Peripheral.width(clearance: clearance.rounded()))
    }
}

struct SplitPlacement {
    let existing: CGRect
    let incoming: CGRect

    static func plan(area: CGRect, current: CGRect, fromLeft: Bool,
                     minimumExisting: CGFloat = 300, minimumIncoming: CGFloat = 300) -> Self? {
        let gap: CGFloat = 6
        let usable = area.width - gap
        guard area.height >= 240, usable >= minimumExisting + minimumIncoming,
              area.contains(CGPoint(x: current.midX, y: current.midY)) else { return nil }
        let free = (fromLeft ? current.minX - area.minX : area.maxX - current.maxX) - gap
        if area.contains(current), current.width >= minimumExisting, free >= minimumIncoming {
            return Self(existing: current, incoming: CGRect(x: fromLeft ? area.minX : current.maxX + gap,
                         y: area.minY, width: free, height: area.height))
        }
        let leftWidth = min(usable - (fromLeft ? minimumExisting : minimumIncoming),
                            max(floor(usable/2), fromLeft ? minimumIncoming : minimumExisting))
        let left = CGRect(x: area.minX, y: area.minY, width: leftWidth, height: area.height)
        let right = CGRect(x: left.maxX + gap, y: area.minY, width: usable-leftWidth, height: area.height)
        return Self(existing: fromLeft ? right : left, incoming: fromLeft ? left : right)
    }
}

/// Rank only within one edge of one screen. Avoid using the order in which
/// ScreenCaptureKit delivered its frames as a proxy for working together.
struct SideOrder {
    struct Card {
        let key: String?
        let widget: Bool
        let aged: Bool
        let lastUse: TimeInterval
    }

    static let widgetsKey = "SpaceMemory.widgetsFirst"
    static let projectsKey = "SpaceMemory.groupTitles"
    var widgetsFirst: Bool
    var groupTitles: Bool

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        Self(widgetsFirst: defaults.object(forKey: widgetsKey) as? Bool ?? true,
             groupTitles: defaults.object(forKey: projectsKey) as? Bool ?? true)
    }

    private static let ignored: Set<String> = [
        "microsoft","powerpoint","excel","word","keynote","finder","chrome","safari","outlook",
        "pptx","docx","xlsx","pdf","untitled","senza","titolo","presentazione","presentation",
        "copia","copy","documento","document","progetto","project","final","finale","bozza",
        "draft","versione","version","download","downloads","desktop","cartella","folder",
        "report","meeting","notes","note","slide","slides","file","nuovo","nuova","new",
        "della","delle","degli","with","from","teams","chatgpt","recents","recenti"
    ]

    // Keep a single anchor per title so a generic shared suffix cannot merge two projects.
    static func projectKey(_ title: String) -> String? {
        let normalized = title.folding(options: [.diacriticInsensitive,.caseInsensitive], locale: Locale(identifier:"en_US_POSIX"))
        for part in normalized.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            let word = String(part)
            guard part.filter({ $0.isLetter }).count >= 4, !ignored.contains(word) else { continue }
            return word
        }
        return nil
    }

    func rank(_ cards: [Card]) -> (indices: [Int], primary: Int) {
        func pinned(_ c: Card) -> Bool { widgetsFirst && c.widget }
        func tier(_ c: Card) -> Int { pinned(c) ? 0 : (c.aged ? 2 : 1) }
        let recent = cards.indices.sorted { i,j in
            let a = cards[i], b = cards[j]
            if tier(a) != tier(b) { return tier(a) < tier(b) }
            if a.lastUse != b.lastUse { return a.lastUse > b.lastUse }
            return i < j
        }
        var groups: [[Int]] = []
        var byTier: [Int:[String:Int]] = [:]
        for i in recent {
            let card = cards[i]
            guard groupTitles, !card.widget, let key = card.key else { groups.append([i]); continue }
            let t = tier(card)
            if let index = byTier[t]?[key] {
                groups[index].append(i)
            } else {
                byTier[t,default:[:]][key] = groups.count
                groups.append([i])
            }
        }
        return (groups.flatMap { $0 }, cards.filter { tier($0) < 2 }.count)
    }
}
