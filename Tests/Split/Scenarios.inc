
extension WindowManager {
    func testPair() {
        let area = CGRect(x:0,y:22,width:1168,height:697)
        let anchor = AXWindow(1, area)
        focus = FocusSession(visible:area,main:anchor)
        focus?.cardsReady=true
        let child = AXWindow(2,CGRect(origin:Screens.parkingOrigin,size:CGSize(width:830,height:520)))
        let old = child.frame!
        let item = makeEntry(window:child,frame:old,capture:WindowCapture(windowID:2,size:old.size))
        item.dockScreenFrame=area
        entries.append(item)
        for edge in [Edge.left,Edge.right] {
            item.dockEdge=edge
            child.minimum=630
            precondition(split(item))
            precondition(!anchor.frame!.intersects(child.frame!) && entries.isEmpty)
            let third = AXWindow(3,old)
            let extra = makeEntry(window:third,frame:old,capture:WindowCapture(windowID:3,size:old.size))
            extra.dockScreenFrame=area
            extra.dockEdge=edge
            entries.append(extra)
            let whole = child.frame
            precondition(split(extra) && stack != nil && entries.isEmpty)
            precondition(!third.frame!.intersects(child.frame!) && !third.frame!.intersects(anchor.frame!))
            let rail = makeEntry(window:AXWindow(4,old),frame:old,capture:WindowCapture(windowID:4,size:old.size))
            rail.dockScreenFrame = area
            rail.dockEdge = edge
            entries.append(rail)
            layOutColumn([rail],width:140)
            reflowGroup()
            let safe = workArea(area)
            precondition(safe.width < area.width)
            for w in [child,third,anchor] { precondition(safe.contains(w.frame!)) }
            layOutColumn([rail],width:0)
            reflowGroup()
            precondition(workArea(area) == area)
            precondition(max(child.frame!.maxX,anchor.frame!.maxX) == area.maxX)
            entries.removeAll { $0 === rail }
            collapseStack(removing:third.id)
            precondition(child.frame == whole && stack == nil)
            finishPair()
            precondition(anchor.frame==area && child.size==old.size && entries.count==1)
            child.minimum=1000
            precondition(!split(item))
            precondition(anchor.frame==area && entries.count==1)
        }
        entries.removeAll()
        let late = (5...11).map { i in
            PendingCard(window: AXWindow(CGWindowID(i),area),frame:area,capture:WindowCapture(windowID:CGWindowID(i),size:area.size))
        }
        dockWhenReady(late,sessionID:focus!.id,started:ProcessInfo.processInfo.systemUptime,deadline:.distantPast)
        precondition(entries.count == 7 && entries.allSatisfy { $0.placeholder && $0.dockEdge != nil && $0.window.origin == Screens.parkingOrigin })
        print("Seven late captures parked, two-sided stack reflow passed")
        print("Pair, asymmetric retry, close and fallback passed on both sides")
    }
}
