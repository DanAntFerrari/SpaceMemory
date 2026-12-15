import AppKit

enum DisplayKind: String, CaseIterable {
    case laptop = "SpaceMemory.display.internal"
    case external = "SpaceMemory.display.external"
    static func kind(_ screen: NSScreen) -> Self {
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        return CGDisplayIsBuiltin(id) != 0 ? .laptop : .external
    }
    static func profile(_ rect: CGRect) -> DisplayProfile {
        guard let screen = NSScreen.screens.first(where: { Screens.visibleFrame(of: $0) == rect }) else { return DisplayProfile() }
        return DisplayProfile.load(kind(screen).rawValue)
    }
}

final class DisplayMenu: NSObject, NSMenuDelegate {
    var changed: (() -> Void)?
    var orderChanged: (() -> Void)?
    let root = NSMenu(title: "Schermi e anteprime")
    override init() {
        super.init()
        root.delegate = self
    }

    static let headerKey = "SpaceMemory.subtleHeader"
    static var subtleHeader: Bool {
        UserDefaults.standard.object(forKey: headerKey) as? Bool ?? true
    }

    @objc private func toggleHeader(_ sender: NSMenuItem) {
        UserDefaults.standard.set(!Self.subtleHeader, forKey: Self.headerKey)
    }

    static let attenuationKey = "SpaceMemory.sideAttenuation"
    static var attenuation: Int {
        let value = UserDefaults.standard.object(forKey: attenuationKey) as? Int ?? 35
        return [0,20,35,55].contains(value) ? value : 35
    }

    @objc private func setAttenuation(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: Self.attenuationKey)
    }

    @objc private func toggleOrder(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String else { return }
        UserDefaults.standard.set(item.state != .on, forKey: key)
        orderChanged?()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let order = SideOrder.load()
        for (name,key,enabled) in [("Widget in alto",SideOrder.widgetsKey,order.widgetsFirst),
                                   ("Raggruppa per titolo",SideOrder.projectsKey,order.groupTitles)] {
            let toggle = menu.addItem(withTitle: name, action: #selector(toggleOrder(_:)), keyEquivalent: "")
            toggle.target = self
            toggle.representedObject = key
            toggle.state = enabled ? .on : .off
        }
        menu.addItem(.separator())
        let choices = NSMenu(title: "Attenuazione laterale")
        menu.addItem(withTitle: choices.title, action: nil, keyEquivalent: "").submenu = choices
        for (name, value) in [("Nessuna",0), ("Leggera",20), ("Media",35), ("Forte",55)] {
            let item = choices.addItem(withTitle: name, action: #selector(setAttenuation(_:)), keyEquivalent: "")
            item.target = self
            item.tag = value
            item.state = Self.attenuation == value ? .on : .off
        }
        let header = menu.addItem(withTitle: "Intestazioni discrete", action: #selector(toggleHeader(_:)), keyEquivalent: "")
        header.target = self
        header.state = Self.subtleHeader ? .on : .off
        menu.addItem(.separator())
        for kind in DisplayKind.allCases {
            let displays = NSScreen.screens.filter { DisplayKind.kind($0) == kind }
            let title = kind == .laptop ? "Schermo integrato" : "Monitor esterni"
            let parent = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            let options = NSMenu(title: title)
            parent.submenu = options
            let profile = DisplayProfile.load(kind.rawValue)
            func heading(_ text: String) {
                options.addItem(withTitle: text, action: nil, keyEquivalent: "").isEnabled = false
            }
            if displays.isEmpty { heading("Profilo disponibile anche senza monitor") }
            for d in displays {
                let r = d.visibleFrame
                heading("\(d.localizedName) · \(Int(r.width)) × \(Int(r.height)) pt")
            }
            func add(_ name: String, _ field: String, _ value: Int, _ selected: Bool) {
                let item = options.addItem(withTitle: name, action: #selector(selectOption(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = [kind.rawValue, field, String(value)]
                item.state = selected ? .on : .off
            }
            for mode in DisplayProfile.Mode.allCases {
                add(mode.title, "mode", mode.rawValue, mode == profile.mode)
            }
            options.addItem(.separator())
            heading("Colonne massime per lato")
            for n in 0...3 {
                add(n == 0 ? "In base allo spazio" : String(n), "columns", n, n == profile.columns)
            }
            options.addItem(.separator())
            heading("Riduci le finestre inattive dopo")
            for n in [5,10,20,0] {
                add(n == 0 ? "Mai" : "\(n) minuti", "minutes", n, n == profile.minutes)
            }
            options.addItem(.separator())
            add("Ripristina questo profilo", "reset", 0, false)
        }
    }

    @objc private func selectOption(_ item: NSMenuItem) {
        guard let args = item.representedObject as? [String], args.count == 3, let n = Int(args[2]) else { return }
        var p = DisplayProfile.load(args[0])
        switch args[1] {
        case "mode": p.mode = DisplayProfile.Mode(rawValue: n) ?? .automatic
        case "columns": p.columns = n
        case "minutes": p.minutes = n
        case "reset": p = DisplayProfile()
        default: return
        }
        p.save(args[0])
        changed?()
    }
}
