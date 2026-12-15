import AppKit
// Run from the repository root with swiftc Sources/SpaceMemoryCore/Peripheral.swift Tests/Peripheral/main.swift -o build/checkPeripheral && build/checkPeripheral
let widths = stride(from: 0, through: 320, by: 1).map { Peripheral.width(clearance: CGFloat($0)) }
precondition(widths == widths.sorted() && widths.first == 36 && widths.last == 240)
var cases = 0
for screen in [CGRect(x: 0, y: 22, width: 1168, height: 697), CGRect(x: -2560,y: -100,width: 2560,height: 1380)] {
    for n in 1...40 {
        for w in [36, 48, 83, 84, 100, 119, 120, 146, 164, 240] {
            for recent in [0, 2, n] {
                let input = (0..<n).map { $0 % 2 == 0 ? CGSize(width: 240, height: 150) : CGSize(width: 200, height: 64) }
                let left = SideLayout.slots(input, screen: screen, width: CGFloat(w), left: true, recentCount: recent)
                let right = SideLayout.slots(input, screen: screen, width: CGFloat(w), left: false, recentCount: recent)
                precondition(left.count == n && right.count == n)
                for (i, slot) in left.enumerated() {
                    let f = slot.frame
                    precondition(screen.contains(f) && screen.contains(right[i].frame))
                    precondition(f.width > 0 && f.height >= 12 && f.maxX <= screen.minX + CGFloat(w) + 4)
                    precondition(f.minX-screen.minX == screen.maxX-right[i].frame.maxX)
                    precondition(!left.prefix(i).contains { $0.frame.intersects(f) })
                }
                if n == 16 && w == 164 && recent == n && screen.width == 1168 {
                    precondition(left.filter { !$0.micro }.count == 5)
                }
                cases += 1
            }
        }
    }
}
print(cases, "mirrored layout pairs verified")
precondition(ChatReader.sidebar("‎Chat, 12") == "12")
precondition(ChatReader.sidebar("Chat con 42") == nil)
precondition(ChatReader.unread("Test, ‎11 messaggi non letti") == 11)
precondition(ChatReader.unread("Test, 1 messaggio non letto") == 1)
precondition(ChatReader.teamsPreview("Chat di gruppo Ultimo messaggio Luca: Test") == "Luca: Test")
precondition(ChatReader.teamsPreview("Canale Ultimo messaggio Test") == nil)
if CommandLine.arguments.contains("--render") {
    _ = NSApplication.shared
    for (width, sample) in [(84,"999+"), (164,"12"), (200,nil),(240,"8"),(175,"12")] {
        let tile = MessageTile(frame: NSRect(x: 0, y: 0, width: width, height: width == 84 ? 42 : (width == 240 || width == 175 ? 70 : 54)))
        let teams = width == 240
        tile.service = teams ? .teams : .whatsapp
        tile.icon = NSWorkspace.shared.icon(forFile: teams ? "/Applications/Microsoft Teams.app" : "/Applications/WhatsApp.app")
        tile.snapshot = ChatSnapshot(count: sample, label: teams ? "Attività · Dock" : "Chat non lette", snippets: ["Luca: Ci sentiamo alle 15?"])
        let image = NSImage(size: tile.frame.size)
        image.lockFocus()
        tile.draw(tile.bounds)
        image.unlockFocus()
        let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "build/sample-\(width).png"))
    }
}
precondition(ChatService(rawValue: "com.apple.MobileSMS") == .messages)
precondition(ChatService.teams.accepts("Chat | Test") && !ChatService.teams.accepts("Riunione"))
precondition(ChatService.telegram.accepts("Telegram"))
precondition(ChatReader.isConversationList("Conversazioni"))
precondition(ChatReader.isConversationList("Chats"))
precondition(!ChatReader.isConversationList("Messaggi"))
precondition(ChatReader.rowPreview("Test, domani alle 14:30") != nil)
precondition(ChatReader.rowPreview("Nome") == nil)
precondition(ChatReader.rowPreview("Test\nSeconda riga") == "Test Seconda riga")
if CommandLine.arguments.contains("--render") {
    let tile = MessageTile(frame: NSRect(x: 0, y: 0, width: 202, height: 74))
    tile.service = .messages
    tile.icon = NSWorkspace.shared.icon(forFile: "/System/Applications/Messages.app")
    tile.snapshot = ChatSnapshot(count: "3",label: "Badge · Dock",snippets: ["Luca: Sono in arrivo", "Anna: A domani"])
    for i in 0...1 {
        tile.index = i
        let image = NSImage(size: tile.frame.size)
        image.lockFocus()
        tile.draw(tile.bounds)
        image.unlockFocus()
        let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "build/messages-\(i).png"))
    }
}
precondition(ChatReader.messagePreview("Luca, in evidenza") == nil)
precondition(ChatReader.messageUnread("Luca, non letto, Test, 14:30"))
precondition(ChatReader.messagePreview("Luca, non letto, Test, 14:30") == "Luca · Test, 14:30")
let testSuite = "SpaceMemory.Test." + UUID().uuidString
let defaults = UserDefaults(suiteName: testSuite)!
defer { defaults.removePersistentDomain(forName: testSuite) }
var profileTests = 0
for mode in DisplayProfile.Mode.allCases {
    for columns in 0...3 {
        for minutes in [0,5,10,20] {
            let p = DisplayProfile(mode: mode, columns: columns, minutes: minutes)
            p.save("internal", to: defaults)
            let saved = DisplayProfile.load("internal", from: defaults)
            precondition(saved.mode == mode && saved.columns == columns && saved.minutes == minutes)
            precondition(DisplayProfile.load("external", from: defaults).mode == .automatic)
            for s in [CGRect(x: 0,y: 22,width: 1168,height: 697), CGRect(x: -2560,y: 0,width: 2560,height: 1380)] {
                precondition((p.width(s, clearance: 0, revealed: false) == 0) == (mode == .hide))
                precondition(p.width(s, clearance: 0, revealed: true) > 0)
                for n in [1,6,16,24,40] {
                    let slots = SideLayout.slots(Array(repeating: CGSize(width: 230, height: 164), count: n), screen: s, width: p.width(s, clearance: 300, revealed: false), left: true, recentCount: n, maxColumns: p.maxColumns(s))
                    precondition(Set(slots.map { $0.frame.minX }).count <= p.maxColumns(s))
                    for (i, slot) in slots.enumerated() {
                        precondition(s.contains(slot.frame) && slot.frame.height > 0)
                        precondition(!slots.prefix(i).contains { $0.frame.intersects(slot.frame) })
                    }
                    profileTests += 1
                }
            }
        }
    }
}
print(profileTests,"display profile cases verified")

var splitTests = 0
for rect in [CGRect(x:0,y:22,width:1168,height:697),CGRect(x:-2560,y:-30,width:2560,height:1380)] {
    for left in [true,false] {
        for margin in [0,48,176,252] {
            let area = rect.insetBy(dx: CGFloat(margin), dy: 0)
            for minNew in [300,450,620] {
                for minOld in [300,430,700] {
                    let result = SplitPlacement.plan(area: area, current: rect, fromLeft: left, minimumExisting: CGFloat(minOld), minimumIncoming: CGFloat(minNew))
                    precondition((result != nil) == (minOld + minNew + 6 <= Int(area.width)))
                    if let r = result {
                        precondition(area.contains(r.existing) && area.contains(r.incoming))
                        precondition(!r.existing.intersects(r.incoming) && (r.incoming.minX < r.existing.minX) == left)
                        precondition(r.existing.width >= CGFloat(minOld) && r.incoming.width >= CGFloat(minNew))
                    }
                    splitTests += 1
                }
            }
        }
        let current = CGRect(x:left ? rect.maxX-500 : rect.minX,y:rect.minY,width:500,height:400)
        precondition(SplitPlacement.plan(area:rect,current:current,fromLeft:left)?.existing == current)
        precondition(SplitPlacement.plan(area:rect,current:current.offsetBy(dx:5000,dy:0),fromLeft:left) == nil)
    }
}
print(splitTests,"split placements checked")

for showCounts in [true,false] {
    for showText in [true,false] {
        let prefs = ChatOptions(counts: showCounts, previews: showText)
        prefs.save(.whatsapp, defaults: defaults)
        precondition(ChatOptions.load(.whatsapp, defaults: defaults) == prefs)
        precondition(ChatOptions.load(.teams, defaults: defaults) == ChatOptions())
        let value = prefs.filtered(ChatSnapshot(count: "2", label: "Unread", snippets: ["A", "B"]))
        precondition((value.count != nil) == showCounts && !value.label.isEmpty == showCounts)
        precondition(!value.snippets.isEmpty == showText)
    }
}
print("Independent per-app count and preview settings verified")

let projectA = SideOrder.projectKey("2026_01_Orione_Proposta_v2.pptx")
precondition(projectA == "orione" && projectA == SideOrder.projectKey("Copia di ÓRIONE - Analisi.xlsx"))
precondition(SideOrder.projectKey("Presentazione 7 - Microsoft PowerPoint") == nil)
let samples: [SideOrder.Card] = [
    .init(key: projectA, widget: false, aged: false, lastUse: 10),
    .init(key: "marte", widget: false, aged: false, lastUse: 20),
    .init(key: projectA, widget: false, aged: false, lastUse: 30),
    .init(key: projectA, widget: false, aged: true, lastUse: 1),
    .init(key: nil, widget: true, aged: true, lastUse: 0),
    .init(key: nil, widget: false, aged: false, lastUse: 10)
]
for (widgets, titles, expected) in [(true,true,[4,2,0,1,5,3]),(true,false,[4,2,1,0,5,3]),
                                  (false,true,[2,0,1,5,3,4]),(false,false,[2,1,0,5,3,4])] {
    defaults.set(widgets,forKey:SideOrder.widgetsKey)
    defaults.set(titles,forKey:SideOrder.projectsKey)
    let result = SideOrder.load(defaults).rank(samples)
    precondition(result.indices == expected && result.primary == (widgets ? 5 : 4))
}
print("Title matching, widget priority, inactive tiers and all four order settings passed")
