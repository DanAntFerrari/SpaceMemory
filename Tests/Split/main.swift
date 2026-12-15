import AppKit
final class AXWindow {
    var frame: CGRect?
    var stillListed: Bool { frame != nil }
    var size: CGSize? { frame?.size }
    var origin: CGPoint? { frame?.origin }
    let id: CGWindowID
    let pid: pid_t = -1
    let isFullScreen = false, isStandard = true
    let appName = "Test", title = "Test"
    var minimum: CGFloat = 0
    init(_ id:CGWindowID, _ rect:CGRect) {self.id=id;frame=rect}
    func setFrame(_ f:CGRect){ frame=f;frame?.size.width=max(f.width,minimum) }
    @discardableResult func setOrigin(_ p:CGPoint) -> Bool {frame?.origin=p;return true}
    func setSize(_ s:CGSize){frame?.size=s}
    func raise(){}
    func raiseWithoutActivating(){}
    static func windowID(of element: AXUIElement) -> CGWindowID? { nil }
    static func focused(ofPID:pid_t)->AXWindow? { nil }
    static func at(_ p:CGPoint)->AXWindow? { nil }
    static func visibleIDs(in screen: CGRect) -> Set<CGWindowID> { [] }
    static func allOnScreen()->[AXWindow]{[]}
}
_ = NSApplication.shared
WindowManager().testPair()
