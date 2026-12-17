import AppKit
import Combine
import SwiftUI
import DiplomatCore

/// Self-test for the app window - `DIPLOMAT_WINDOW_TEST=1`.
///
/// What a launch decides before anything is on screen: an unattended start is read off
/// the environment and removed from it, and the window is a regular one that a close
/// keeps for the next open; its tooltips are AppKit's; its scroll views keep to their
/// top-left; the Pipeline screen fills it, and its graph's mouse zooms, pans and picks; and
/// an older login agent gets the unattended mark and an older agent the launcher in front
/// of its binary, on a scratch plist, and
/// one launchd still runs from that older plist is loaded again, against a stand-in
/// launchctl; and the Store reads and sets the agents Settings turns on and off through
/// `install/`'s scripts, on a scratch home.
/// Orders no window in, so it takes no focus; showing, reopening and focus are checked
/// by `scripts/macos-vm-test.sh` in a VM.
///
///     DIPLOMAT_WINDOW_TEST=1 swift run Diplomat
@MainActor
enum WindowTest {
    static func run() -> Bool {
        var failures: [String] = []
        func check(_ name: String, _ cond: Bool, _ detail: String = "") {
            if cond { print("  ok    \(name)") }
            else { print("  FAIL  \(name) \(detail)"); failures.append(name) }
        }

        print("launch mode: who opens the window")
        setenv(LaunchMode.backgroundVar, "1", 1)
        LaunchMode.adopt(from: ProcessInfo.processInfo.environment)
        check("DIPLOMAT_BACKGROUND=1 is an unattended start", LaunchMode.background)
        check("…and is gone from the environment, so nothing started from here inherits it",
              getenv(LaunchMode.backgroundVar) == nil)
        for value in ["0", "true", ""] {
            LaunchMode.adopt(from: [LaunchMode.backgroundVar: value])
            check("DIPLOMAT_BACKGROUND=\"\(value)\" is not", !LaunchMode.background)
        }
        LaunchMode.adopt(from: [:])
        check("no variable is an attended start", !LaunchMode.background)

        print("window: a regular one, kept across a close")
        let main = MainWindow(store: Store())
        let w = main.window
        let mask = w.styleMask
        check("titled, closable, miniaturizable and resizable",
              mask.isSuperset(of: [.titled, .closable, .miniaturizable, .resizable]), "\(mask)")
        check("not a panel", !(w is NSPanel))
        check("titled Diplomat", w.title == "Diplomat", "got \(w.title)")
        check("not up until shown", !w.isVisible)
        check("an ordinary window level, not floating", w.level == .normal, "\(w.level)")
        if let screen = NSScreen.main?.visibleFrame {
            check("the first frame fits the screen",
                  w.frame.width <= screen.width && w.frame.height <= screen.height,
                  "\(w.frame.size) on \(screen.size)")
            check("…and shows the whole panel where the screen has room",
                  screen.width < MainRoot.fullWidth
                      || w.contentRect(forFrameRect: w.frame).width >= MainRoot.fullWidth,
                  "\(w.frame.size)")
        }
        check("a narrower window is allowed, the panel scrolling sideways",
              w.contentMinSize.width < MainRoot.width && w.contentMinSize.width > 0,
              "min \(w.contentMinSize.width)")
        check("a close keeps it for the next open", !w.isReleasedWhenClosed)
        check("it opens with no field focused", w.initialFirstResponder === w.contentView)

        print("tooltips: plain AppKit strings, gone with their view")
        w.contentView?.layoutSubtreeIfNeeded()
        let tips = toolTips(in: w.contentView)
        check("the header buttons' tooltips are on NSViews",
              ["Refresh", "Settings", "Quit"].allSatisfy(tips.contains), "\(tips.sorted())")
        // The object whose hover timer crashed reading a torn-down view's text (#238).
        // A menu item's `.help` installs none.
        let manager = NSSelectorFromString("_dynamicToolTipManager")
        let panelManager = w.contentView.flatMap { $0.responds(to: manager) ? $0.perform(manager) : nil }
        check("the panel has no SwiftUI dynamic tooltip manager",
              w.contentView?.responds(to: manager) == true && panelManager == nil,
              panelManager.map { "\($0.takeUnretainedValue())" } ?? "AppKit no longer answers \(manager)")
        let menu = NSHostingView(rootView: MenuHelpProbe())
        let menuWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                  styleMask: [.titled], backing: .buffered, defer: true)
        menuWindow.isReleasedWhenClosed = false
        menuWindow.contentView = menu
        menu.layoutSubtreeIfNeeded()
        check("…and a menu item's .help installs none", menu.perform(manager) == nil)
        let probe = NSHostingView(rootView: TooltipProbe(shown: true))
        let probeWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                   styleMask: [.titled], backing: .buffered, defer: true)
        probeWindow.isReleasedWhenClosed = false
        probeWindow.contentView = probe
        probe.layoutSubtreeIfNeeded()
        check("a shown view's tooltip is there", toolTips(in: probe).contains("probe"),
              "\(toolTips(in: probe))")
        let hit = probe.hitTest(NSPoint(x: 100, y: 50))
        check("a click passes through it to the view beneath", hit?.toolTip == nil,
              "hit \(hit.map { "\($0)" } ?? "nothing")")
        probe.rootView = TooltipProbe(shown: false)
        probe.layoutSubtreeIfNeeded()
        check("…and leaves with the view", !toolTips(in: probe).contains("probe"),
              "\(toolTips(in: probe))")
        w.close()
        check("a closed window still has the panel", w.contentViewController != nil && !w.isVisible)
        check("the last window closing does not quit the app",
              !AppDelegate().applicationShouldTerminateAfterLastWindowClosed(NSApp))
        check("a headless window records no frame in the live app's defaults",
              w.frameAutosaveName.isEmpty, "got \(w.frameAutosaveName)")

        print("scroll views: each keeps to its content's top-left")
        let wide = Store()
        // One chain five columns wide over 40 lone issues: wider and taller than the graph's viewport.
        let ids = (0..<45).map { "https://github.com/o/r/issues/\($0)" }
        let items: [PipelineItem] = ids.map { id in
            PipelineItem(id: id, source: .github, kind: .issue, label: "#1", title: "Issue", repo: "o/r",
                         state: "open", writable: true, stage: .unrated, lane: .unrated, mine: true)
        }
        let nodes: [PipelineGraph.Node] = ids.indices.map { i in
            PipelineGraph.Node(id: ids[i], column: i < 5 ? i : 0, row: i < 5 ? 0 : i - 4)
        }
        let edges: [PipelineGraph.Edge] = (1..<5).map { i in
            PipelineGraph.Edge(from: ids[i - 1], to: ids[i], kind: .stacked)
        }
        wide.pipelineResult = PipelineTickResult(at: Date(), items: items,
                                                 graph: PipelineGraph(nodes: nodes, edges: edges))
        // The operator's defaults may switch the picked root off, which hides the graph.
        wide.pipelineRoots = nil
        let pipeline = MainWindow(store: wide, screen: .pipeline).window
        pipeline.setContentSize(NSSize(width: MainRoot.width - 300, height: 500))
        pipeline.contentView?.layoutSubtreeIfNeeded()
        let scrolling = scrollViews(in: pipeline.contentView).filter {
            let doc = $0.documentView?.frame.size ?? .zero, clip = $0.contentView.bounds.size
            return doc.width > clip.width || doc.height > clip.height
        }
        check("in a window narrower than the panel, the page scrolls",
              scrolling.count == 1, "\(scrolling.count) scroll")
        check("…and opens at its content's top-left",
              scrolling.allSatisfy { $0.contentView.bounds.origin == .zero },
              "\(scrolling.map(\.contentView.bounds.origin))")
        let room = views(PipelineMouseView.self, in: pipeline.contentView).first?.bounds.size ?? .zero
        let whole = PipelineLayout.make(wide.pipelineResult!, lane: nil).size
        check("…and the Pipeline graph, bigger than its room, is cut at its edges for a drag to pan",
              room.width > 0 && room.width < whole.width && room.height < whole.height, "\(room) of \(whole)")
        pipeline.close()

        print("Pipeline: fills the window; the panel keeps its screen")
        let filled = MainWindow(store: wide, screen: .pipeline).window
        filled.setContentSize(NSSize(width: MainRoot.fullWidth + 300, height: 800))
        settle(filled)
        let size = filled.contentView?.bounds.size ?? .zero
        let graph = views(PipelineMouseView.self, in: filled.contentView).first.map { $0.convert($0.bounds, to: nil) }
        check("the Pipeline graph spans the window but for the margins and the detail column",
              graph.map {
                  abs($0.minX - 10) < 0.5 && abs($0.minY - 10) < 0.5
                      && abs($0.maxX - (size.width - 10 - 12 - PipelineView.detailWidth)) < 0.5
              } == true,
              "\(graph.map { "\($0)" } ?? "no graph") in \(size)")
        func onSettings() -> Bool {
            views(NSSearchField.self, in: filled.contentView).contains { $0.placeholderString == SettingsView.searchPrompt }
        }
        NotificationCenter.default.post(name: MainWindow.openSettings, object: nil)
        settle(filled)
        check("a switch from it to Settings lands there", onSettings())
        filled.setContentSize(NSSize(width: MainRoot.width - 300, height: 800))
        settle(filled)
        check("…and Settings stays up as the window narrows past the panel", onSettings())
        filled.close()

        print("Settings: Esc clears a search, then closes the screen")
        var settingsShown = true
        let searched = NSWindow(contentRect: NSRect(x: 0, y: 0, width: MainRoot.fullWidth, height: 600),
                                styleMask: [.titled], backing: .buffered, defer: false)
        searched.isReleasedWhenClosed = false
        searched.contentView = NSHostingView(rootView: SettingsView(
            isPresented: Binding(get: { settingsShown }, set: { settingsShown = $0 }), query: "memory")
            .environmentObject(wide).frame(width: MainRoot.fullWidth, height: 600))
        settle(searched)
        let field = views(NSSearchField.self, in: searched.contentView).first
        let searchedFor = field?.stringValue
        pressEscape(searched)
        let afterOne = (field?.stringValue, settingsShown)
        pressEscape(searched)
        check("one Esc empties the search and keeps Settings up, a second closes it",
              searchedFor == "memory" && afterOne == ("", true) && !settingsShown,
              "\(searchedFor ?? "nil") → \(afterOne) → \(settingsShown)")
        searched.close()
        func selected(height: CGFloat) -> NSWindow {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: MainRoot.width, height: height),
                             styleMask: [.titled], backing: .buffered, defer: true)
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: PipelineView(isPresented: .constant(true), graph: PipelineGraphModel(selected: [ids[0]]))
                .environmentObject(wide).frame(width: MainRoot.width, height: height))
            settle(w)
            return w
        }
        let short = selected(height: 200)
        let beside = scrollViews(in: short.contentView)
        check("a selected card's detail taller than the screen scrolls beside the graph",
              beside.count == 1 && beside.allSatisfy {
                  short.contentView?.bounds.contains($0.convert($0.bounds, to: nil)) == true
              },
              "\(beside.map { $0.convert($0.bounds, to: nil) })")
        // The detail's id line, and Start fix's tooltip, which on an unrated issue holds whatever the switches.
        let fixTip = "Only for a candidate issue Diplomat may write to"
        let depths = { (w: NSWindow) in [scrollDepth(of: ids[0], in: w.contentView), scrollDepth(of: fixTip, in: w.contentView)] }
        check("…its actions with it, too short a window leaving the detail no room under them",
              depths(short) == [1, 1], "\(depths(short))")
        let roomy = selected(height: 400)
        check("…and in a taller one, the detail alone, under actions that stay put",
              depths(roomy) == [1, 0], "\(depths(roomy))")

        print("Pipeline: arrow keys step the selection across the graph, kept in view")
        let keyedGraph = PipelineGraphModel()
        let keyed = hosted(PipelineView(isPresented: .constant(true), graph: keyedGraph), store: wide,
                           size: NSSize(width: MainRoot.fullWidth, height: 500))
        let frames = Dictionary(uniqueKeysWithValues: PipelineLayout.make(wide.pipelineResult!, lane: nil)
            .cards.map { ($0.item.id, $0.frame) })
        func shown(_ i: Int) -> Bool {
            let f = frames[ids[i]]!, z = keyedGraph.zoom, pan = keyedGraph.pan
            return CGRect(origin: .zero, size: keyedGraph.room)
                .contains(CGRect(x: f.minX * z + pan.x, y: f.minY * z + pan.y, width: f.width * z, height: f.height * z))
        }
        // The detail pane's id line is the only tooltip that is a bare item URL.
        func picked() -> [String] { ids.filter(toolTips(in: keyed.contentView).contains) }
        check("the chain's end and the last card start out of the graph's view", !shown(4) && !shown(ids.count - 1),
              "room \(keyedGraph.room), pan \(keyedGraph.pan)")
        for (key, want) in [(rightArrow, 0), (rightArrow, 1), (rightArrow, 2), (rightArrow, 3),
                            (rightArrow, 4), (rightArrow, 4), (downArrow, 5), (upArrow, 0),
                            (leftArrow, 0), (upArrow, 0), (downArrow, 5), (downArrow, 6)] {
            press(keyed, key)
            settle(keyed)
            check("\(key.name) selects card \(want), in view", picked() == [ids[want]] && shown(want),
                  "picked \(picked()), pan \(keyedGraph.pan) of \(keyedGraph.room)")
        }
        let rest = (7..<ids.count).filter { i in press(keyed, downArrow); return !(keyedGraph.selection.ids == [ids[i]] && shown(i)) }
        check("down through the rest of the column, each card in view", rest.isEmpty, "missed \(rest)")
        keyed.close()

        print("Pipeline: the mouse zooms, pans and picks")
        wide.pipelineEnabled = true
        let mouseGraph = PipelineGraphModel()
        let moused = hosted(PipelineView(isPresented: .constant(true), graph: mouseGraph), store: wide,
                            size: NSSize(width: MainRoot.fullWidth, height: 500))
        let mouse = views(PipelineMouseView.self, in: moused.contentView).first
        /// Where card `i`'s middle is drawn, in the window.
        func card(_ i: Int) -> NSPoint {
            let f = frames[ids[i]]!, z = mouseGraph.zoom, pan = mouseGraph.pan
            return mouse?.convert(NSPoint(x: f.midX * z + pan.x, y: f.midY * z + pan.y), to: nil) ?? .zero
        }
        // Straight to the view the window's hit test picks, as `sendEvent` would: a window never
        // made key takes each click as the one that activates it.
        var pressed: NSView?
        func mouseEvent(_ type: NSEvent.EventType, _ at: NSPoint, _ flags: NSEvent.ModifierFlags) {
            guard let event = NSEvent.mouseEvent(with: type, location: at, modifierFlags: flags,
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: moused.windowNumber, context: nil, eventNumber: 0,
                                                 clickCount: 1, pressure: 1) else { return }
            switch type {
            case .leftMouseDown:
                pressed = moused.contentView?.hitTest(at)
                pressed?.mouseDown(with: event)
            case .leftMouseDragged: pressed?.mouseDragged(with: event)
            default: pressed?.mouseUp(with: event)
            }
        }
        func click(_ at: NSPoint, _ flags: NSEvent.ModifierFlags = []) {
            mouseEvent(.leftMouseDown, at, flags)
            mouseEvent(.leftMouseUp, at, flags)
            settle(moused)
        }
        func drag(_ from: NSPoint, _ to: NSPoint, _ flags: NSEvent.ModifierFlags = []) {
            mouseEvent(.leftMouseDown, from, flags)
            for t in [0.25, 0.5, 1.0] {
                mouseEvent(.leftMouseDragged, NSPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t), flags)
            }
            mouseEvent(.leftMouseUp, to, flags)
            settle(moused)
        }
        /// A wheel's `lines`, or a trackpad's `points`, `coasting` on after the fingers lift, to the
        /// view under `point`: the scroll the graph takes ahead of AppKit's routing.
        func scroll(_ point: NSPoint, lines: Int32 = 0, points: Int32 = 0, coasting: Bool = false) {
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: lines == 0 ? .pixel : .line, wheelCount: 1,
                                      wheel1: lines == 0 ? points : lines, wheel2: 0, wheel3: 0) else { return }
            // Made with no window, the event takes its screen point as its point in the window.
            event.location = CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.height ?? 0) - point.y)
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: lines == 0 ? 1 : 0)
            if coasting { event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 2) }
            if let wheel = NSEvent(cgEvent: event) { moused.contentView?.hitTest(point)?.scrollWheel(with: wheel) }
            settle(moused)
        }
        func tipped(_ tip: String) -> Bool { tipViews(in: moused.contentView).contains { $0.toolTip == tip } }
        check("the graph's mouse takes the presses on a card and between cards",
              mouse != nil && [card(0), NSPoint(x: card(0).x + frames[ids[0]]!.width / 2 + 5, y: card(0).y)]
                .allSatisfy { moused.contentView?.hitTest($0) === mouse })
        click(card(2))
        check("a click picks a card, its detail shown", mouseGraph.selection.ids == [ids[2]] && ids.filter(toolTips(in: moused.contentView).contains) == [ids[2]],
              "\(mouseGraph.selection)")
        click(card(5), .command)
        check("a ⌘-click adds one", mouseGraph.selection.ids == [ids[2], ids[5]])
        click(card(7), .shift)
        check("a ⇧-click adds the run from the one clicked last", mouseGraph.selection.ids == Set([2, 5, 6, 7].map { ids[$0] }),
              "\(mouseGraph.selection)")
        click(card(6), .command)
        check("…and a ⌘-click drops one", mouseGraph.selection.ids == Set([2, 5, 7].map { ids[$0] }))
        let rateTip = "3 of 3: Queue its rating from a sync started now, past the ones a sync asks for itself"
        check("three picked: Rate now and Authorize takeover act on all three",
              tipped(rateTip) && tipped("3 of 3: Hand it to Diplomat in a sync started now: a fix candidate whatever its rating or triage"),
              "\(toolTips(in: moused.contentView).filter { $0.contains("of 3") })")
        click(NSPoint(x: card(0).x + frames[ids[0]]!.width / 2 + 5, y: card(0).y), .command)
        check("a ⌘-click between cards keeps the pick", mouseGraph.selection.ids.count == 3)
        drag(card(3), NSPoint(x: card(3).x, y: card(3).y + 2.5))
        check("a press moved under 3 points is a click", mouseGraph.selection.ids == [ids[3]] && mouseGraph.pan == .zero,
              "\(mouseGraph.selection), \(mouseGraph.pan)")
        click(NSPoint(x: card(0).x + frames[ids[0]]!.width / 2 + 5, y: card(0).y))
        check("a plain one picks none", mouseGraph.selection.ids.isEmpty)
        drag(NSPoint(x: card(0).x - 20, y: card(0).y + 20), NSPoint(x: card(1).x, y: card(1).y - 20), .shift)
        check("a ⇧-drag picks the cards its band touches", mouseGraph.selection.ids == [ids[0], ids[1]],
              "\(mouseGraph.selection)")
        let before = mouseGraph.pan
        drag(card(6), NSPoint(x: card(6).x, y: card(6).y + 120))
        check("a drag pans the graph with it, picking nothing",
              abs(mouseGraph.pan.y - (before.y - 120)) < 0.5 && mouseGraph.pan.x == before.x
                  && mouseGraph.selection.ids == [ids[0], ids[1]], "\(before) → \(mouseGraph.pan)")
        let panned = mouseGraph.pan
        drag(card(6), NSPoint(x: card(6).x, y: card(6).y + 120), .command)
        check("a ⌘-drag neither pans nor picks", mouseGraph.pan == panned && mouseGraph.selection.ids == [ids[0], ids[1]],
              "\(mouseGraph.pan), \(mouseGraph.selection)")
        click(card(5), [.command, .shift])
        click(card(7), [.command, .shift])
        check("⇧ with ⌘ on a click adds a run, as ⇧ alone does",
              mouseGraph.selection.ids == Set([0, 1, 5, 6, 7].map { ids[$0] }), "\(mouseGraph.selection)")
        let pointer = card(6), under = mouseGraph.graphPoint(mouse?.convert(pointer, from: nil) ?? .zero)
        scroll(pointer, lines: 3)
        let zoomed = mouseGraph.zoom
        let still = mouseGraph.graphPoint(mouse?.convert(pointer, from: nil) ?? .zero)
        check("the wheel zooms in about the pointer", zoomed > 1.2 && hypot(still.x - under.x, still.y - under.y) < 0.5,
              "zoom \(zoomed), \(under) → \(still)")
        // Just inside two corners of what is shown of it: the tooltip's rect is the card's as drawn.
        let hovers = ids.indices.compactMap { i -> Bool? in
            guard let mouse, let item = wide.pipelineResult?.items.first(where: { $0.id == ids[i] }) else { return nil }
            let middle = mouse.convert(card(i), from: nil), size = frames[ids[i]]!.size
            let shown = CGRect(x: middle.x - size.width * zoomed / 2, y: middle.y - size.height * zoomed / 2,
                               width: size.width * zoomed, height: size.height * zoomed).intersection(mouse.bounds)
            guard shown.width > 2, shown.height > 2 else { return nil }
            return [CGPoint(x: shown.minX + 1, y: shown.minY + 1), CGPoint(x: shown.maxX - 1, y: shown.maxY - 1)].allSatisfy {
                mouse.view(mouse, stringForToolTip: 0, point: $0, userData: nil) == PipelineTint.hover(item)
            }
        }
        check("…each card's tooltip over where it is drawn", hovers.count >= 2 && !hovers.contains(false), "\(hovers)")
        check("…the zoom chip saying how far", tipped(PipelineView.zoomTip))
        scroll(pointer, lines: -3)
        check("…and back out", abs(mouseGraph.zoom - 1) < 0.001, "zoom \(mouseGraph.zoom)")
        scroll(pointer, lines: -40)
        check("…no further than 30%", mouseGraph.zoom == PipelineZoom.range.lowerBound, "zoom \(mouseGraph.zoom)")
        scroll(pointer, points: 50)
        check("a trackpad's 50 points zoom as a wheel's notch", abs(mouseGraph.zoom - 0.33) < 1e-9, "zoom \(mouseGraph.zoom)")
        scroll(pointer, points: 50, coasting: true)
        check("…not its coasting on", abs(mouseGraph.zoom - 0.33) < 1e-9, "zoom \(mouseGraph.zoom)")
        moused.close()
        wide.pipelineEnabled = false

        print("Pipeline: 300 cards zoom without each being laid out again")
        let crowd = Store()
        // Shaped as a busy operator's are: most from other repos, labelled at length, read-only and rated.
        let crowdIds = (0..<300).map { "https://github.com/o/r/issues/\(1000 + $0)" }
        crowd.pipelineResult = PipelineTickResult(
            at: Date(),
            items: crowdIds.indices.map { i in
                PipelineItem(id: crowdIds[i], source: .github, kind: i % 2 == 0 ? .issue : .pr,
                             label: i % 5 == 0 ? "#\(1000 + i)" : "an-org/a-long-repository-name#\(1000 + i)",
                             title: "Issue \(i): a title as long as most are, which the card cuts at its second line",
                             repo: "o/r", state: "open", writable: i % 3 == 0, rating: PipelineRating(risk: .low, complexity: .medium),
                             stage: PipelineStage.allCases[i % PipelineStage.allCases.count], lane: .unrated, mine: true)
            },
            graph: PipelineGraph(nodes: crowdIds.indices.map { PipelineGraph.Node(id: crowdIds[$0], column: $0 % 3, row: $0 / 3) },
                                 edges: crowdIds.indices.filter { $0 % 3 > 0 }.map {
                                     PipelineGraph.Edge(from: crowdIds[$0 - 1], to: crowdIds[$0], kind: .fixes)
                                 }))
        crowd.pipelineRoots = nil
        crowd.pipelineEnabled = true
        let crowdGraph = PipelineGraphModel()
        let crowded = hosted(PipelineView(isPresented: .constant(true), graph: crowdGraph), store: crowd,
                             size: NSSize(width: MainRoot.fullWidth, height: 900))
        let crowdLayout = views(PipelineMouseView.self, in: crowded.contentView).first?.layout ?? PipelineLayout()
        let middle = CGPoint(x: crowdGraph.room.width / 2, y: crowdGraph.room.height / 2)
        // A trackpad's steps, from 100% to 45%, each laid out and drawn before the next.
        let zoomFrom = ProcessInfo.processInfo.systemUptime
        for _ in 0..<42 {
            crowdGraph.zoom(to: PipelineZoom.zoomed(crowdGraph.zoom, notches: -0.2), at: middle, crowdLayout)
            RunLoop.main.run(until: Date())
            crowded.contentView?.layoutSubtreeIfNeeded()
            crowded.contentView?.displayIfNeeded()
            CATransaction.flush()
        }
        let took = ProcessInfo.processInfo.systemUptime - zoomFrom
        check("a trackpad zooms 300 cards from 100% to 45% within 2 s", crowdLayout.cards.count == 300 && took < 2,
              String(format: "%d cards, %.2f s at %.0f%%", crowdLayout.cards.count, took, crowdGraph.zoom * 100))
        crowded.close()

        let busy = Store()
        let panel = MainWindow(store: busy).window
        panel.setContentSize(NSSize(width: MainRoot.width - 300, height: 500))
        panel.contentView?.layoutSubtreeIfNeeded()
        busy.auditEntries = (0..<300).map {
            AuditEntry(at: "2026-11-24T12:00:00Z", source: "auto", action: "poll", detail: "entry \($0)")
        }
        panel.contentView?.layoutSubtreeIfNeeded()
        let page = scrollViews(in: panel.contentView).first
        check("…and the page stays there as its activity feed loads in",
              page?.contentView.bounds.origin == .zero
                  && (page?.documentView?.frame.height ?? 0) > (page?.contentView.bounds.height ?? .infinity),
              "\(page.map { "\($0.contentView.bounds.origin) of \($0.documentView?.frame.size ?? .zero)" } ?? "no scroll view")")
        panel.close()

        print("login agent: an older plist is marked unattended")
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("diplomat-window-\(getpid())")
        try? fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let plist = scratch.appendingPathComponent("agent.plist")
        let old: [String: Any] = ["Label": Daemon.label, "ProgramArguments": ["/x/Diplomat"],
                                  "RunAtLoad": true, "EnvironmentVariables": ["KEEP": "me"]]
        try? PropertyListSerialization.data(fromPropertyList: old, format: .xml, options: 0).write(to: plist)
        check("a plist without the mark is rewritten", Daemon.markLoginStartUnattended(plist: plist))
        let read = (try? Data(contentsOf: plist)).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        } ?? [:]
        let env = read["EnvironmentVariables"] as? [String: String] ?? [:]
        check("…with DIPLOMAT_BACKGROUND=1", env[LaunchMode.backgroundVar] == "1", "\(env)")
        check("…and every other key kept",
              env["KEEP"] == "me" && read["Label"] as? String == Daemon.label
                  && read["RunAtLoad"] as? Bool == true
                  && read["ProgramArguments"] as? [String] == ["/x/Diplomat"], "\(read)")
        check("a marked plist is left alone", !Daemon.markLoginStartUnattended(plist: plist))
        let linked = scratch.appendingPathComponent("linked.plist")
        try? PropertyListSerialization.data(fromPropertyList: old, format: .xml, options: 0).write(to: plist)
        try? fm.createSymbolicLink(atPath: linked.path, withDestinationPath: "agent.plist")
        check("a symlinked plist is rewritten", Daemon.markLoginStartUnattended(plist: linked))
        let target = (try? Data(contentsOf: plist)).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }?["EnvironmentVariables"] as? [String: String] ?? [:]
        check("…through the link, which stays one",
              target[LaunchMode.backgroundVar] == "1"
                  && (try? fm.destinationOfSymbolicLink(atPath: linked.path)) == "agent.plist",
              "\(target)")
        let absent = scratch.appendingPathComponent("none.plist")
        check("no plist, no agent: nothing is written",
              !Daemon.markLoginStartUnattended(plist: absent) && !fm.fileExists(atPath: absent.path))

        print("agents: an older plist starts the binary through the launcher, made where it is missing")
        let launcher = scratch.appendingPathComponent("Application Support/Diplomat/Diplomat")
        let binary = scratch.appendingPathComponent("chk/Diplomat.app/Contents/MacOS/Diplomat").path
        let other = scratch.appendingPathComponent("other.plist")
        func direct(_ binary: String, _ more: [String] = [], at url: URL = plist, program: String? = nil) {
            var old: [String: Any] = ["Label": "\(Daemon.label).watchdog", "ProgramArguments": [binary] + more,
                                      "StartInterval": 300]
            old["Program"] = program
            try? PropertyListSerialization.data(fromPropertyList: old, format: .xml, options: 0).write(to: url)
        }
        func agent(_ url: URL = plist) -> [String: Any] {
            (try? Data(contentsOf: url)).flatMap {
                try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
            } ?? [:]
        }
        func program(_ url: URL = plist) -> [String] { agent(url)["ProgramArguments"] as? [String] ?? [] }
        func isLauncher() -> Bool { (try? fm.destinationOfSymbolicLink(atPath: launcher.path)) == "/usr/bin/env" }
        func rewritten(_ plists: [URL], onto link: URL = launcher) -> [URL] {
            Daemon.rewriteOntoLauncher(plists: plists, launcher: link)
        }
        check("no plist: no launcher is made",
              rewritten([absent]).isEmpty && (try? fm.attributesOfItem(atPath: launcher.path)) == nil)
        direct(binary)
        check("a plist naming the binary is rewritten", rewritten([plist, absent]) == [plist])
        check("…to start the launcher with the binary as its argument",
              program() == [launcher.path, binary], "\(program())")
        check("…the launcher made, a link to /usr/bin/env", isLauncher())
        check("…and every other key kept",
              agent()["Label"] as? String == "\(Daemon.label).watchdog" && agent()["StartInterval"] as? Int == 300,
              "\(agent())")
        check("a plist starting the launcher is left alone", rewritten([plist]).isEmpty)
        try? fm.removeItem(at: launcher)
        check("…its launcher, gone, made again", rewritten([plist]).isEmpty && isLauncher())
        try? fm.removeItem(at: launcher)
        try? Data("/usr/bin/env".utf8).write(to: launcher)
        _ = rewritten([plist])
        check("…and a file where it belongs replaced by the link", isLauncher())
        let elsewhere = scratch.appendingPathComponent("other checkout/Diplomat.app/Contents/MacOS/Diplomat").path
        direct(elsewhere, ["--flag"], at: other)
        check("another checkout's binary starts through the same launcher, its arguments kept",
              rewritten([other]) == [other] && program(other) == [launcher.path, elsewhere, "--flag"],
              "\(program(other))")
        for (what, path) in [("a path holding =", "a=b/Diplomat.app/Contents/MacOS/Diplomat"),
                             ("anything but a bundle's binary", "chk/Diplomat.app/Contents/Resources/Diplomat")] {
            let path = scratch.appendingPathComponent(path).path
            direct(path, at: other)
            check("a plist starting \(what) is left alone",
                  rewritten([other]).isEmpty && program(other) == [path], "\(program(other))")
        }
        direct(binary, at: other, program: binary)
        check("a plist with a Program, which launchd runs instead, is left alone",
              rewritten([other]).isEmpty && program(other) == [binary], "\(program(other))")
        let blocked = scratch.appendingPathComponent("blocked")
        try? Data().write(to: blocked)
        direct(binary, at: other)
        check("where no launcher can be made, nothing is written",
              rewritten([other], onto: blocked.appendingPathComponent("Diplomat")).isEmpty
                  && program(other) == [binary], "\(program(other))")
        check("every agent the installers write is on the list the launch rewrites",
              Daemon.agentLabels.map { Daemon.plist($0).lastPathComponent }
                  == ["com.ignacy.diplomat.plist", "com.ignacy.diplomat.autoupdate.plist",
                      "com.ignacy.diplomat.watchdog.plist"], "\(Daemon.agentLabels)")

        print("agents: one still loaded from its older plist is loaded again, between runs")
        let watchdog = "\(Daemon.label).watchdog"
        let domain = "gui/\(getuid())"
        // `launchctl print`'s layout, nested blocks included.
        func job(_ program: String, _ state: String) -> (status: Int32, out: String) {
            (0, "\(domain)/\(watchdog) = {\n\tactive count = 0\n\tpath = \(plist.path)\n\ttype = LaunchAgent\n"
                + "\tstate = \(state)\n\n\tprogram = \(program)\n\targuments = {\n\t\t\(program)\n\t}\n\n"
                + "\tendpoints = {\n\t\t\"\(watchdog)\" = {\n\t\t\tport = 0x1\n\t\t\tstate = active\n\t\t}\n\t}\n}\n")
        }
        /// `wait` nil is the default one.
        func reload(_ prints: [(status: Int32, out: String)], wait: TimeInterval? = nil, plist url: URL = plist,
                    bootstrap: Int32 = 0) -> (Bool, [[String]]) {
            var calls: [[String]] = [], left = prints
            let launchctl = { (args: [String]) -> (status: Int32, out: String) in
                calls.append(args)
                if args[0] == "bootstrap" { return (bootstrap, "") }
                return args[0] == "print" && !left.isEmpty ? left.removeFirst() : (0, "")
            }
            let did = wait.map { Daemon.reloadIfStale(watchdog, plist: url, wait: $0, launchctl: launchctl) }
                ?? Daemon.reloadIfStale(watchdog, plist: url, launchctl: launchctl)
            return (did, calls)
        }
        let reloaded = [["bootout", "\(domain)/\(watchdog)"], ["bootstrap", domain, plist.path]]
        let stale = reload([job(binary, "not running")])
        check("a job starting the binary the plist no longer names is booted out and loaded again",
              stale.0 && stale.1 == [["print", "\(domain)/\(watchdog)"]] + reloaded, "\(stale)")
        let current = reload([job(launcher.path, "not running")])
        check("a job starting what the plist names is left alone",
              !current.0 && current.1.count == 1, "\(current)")
        direct(launcher.path, [binary], at: other, program: binary)
        let named = reload([job(binary, "not running")], plist: other)
        check("…a plist's Program counting as what it names", !named.0 && named.1.count == 1, "\(named)")
        let unloaded = reload([(113, "Could not find service \"\(watchdog)\" in domain for user gui: 501\n")])
        check("an agent that is not loaded is not loaded", !unloaded.0 && unloaded.1.count == 1, "\(unloaded)")
        let running = reload([job(binary, "running"), job(binary, "not running")])
        check("a run in progress is waited out, then the job reloaded",
              running.0 && running.1.count == 4 && Array(running.1.suffix(2)) == reloaded, "\(running)")
        let stuck = reload([job(binary, "running")], wait: 0)
        check("…and left running past the wait", !stuck.0 && stuck.1.count == 1, "\(stuck)")
        let refused = reload([job(binary, "not running")], bootstrap: 5)
        check("a bootstrap launchctl refuses is no reload", !refused.0 && refused.1.count == 3, "\(refused)")
        let unreadable = reload([(0, "\(domain)/\(watchdog) = {\n}\n")])
        check("output it cannot read reloads nothing", !unreadable.0 && unreadable.1.count == 1, "\(unreadable)")

        print("agents: a GUI launch rewrites every agent and reloads the scheduled ones, off its thread")
        let agents = scratch.appendingPathComponent("agents")
        try? fm.createDirectory(at: agents, withIntermediateDirectories: true)
        func at(_ label: String) -> URL { agents.appendingPathComponent("\(label).plist") }
        for label in Daemon.agentLabels { direct(binary, at: at(label)) }
        let lock = NSLock(), finished = DispatchSemaphore(value: 0)
        var printed: [String] = [], reloadedLabels: [String] = []
        let began = Date()
        Daemon.startAgentsThroughLauncher(plist: at, launcher: launcher, launchctl: { args in
            lock.lock(); defer { lock.unlock() }
            guard args[0] == "print", let label = args[1].split(separator: "/").last.map(String.init)
            else { return (0, "") }
            printed.append(label)
            // The watchdog mid-run for a second, as the one that launched the app is.
            let busy = label == watchdog && printed.filter { $0 == watchdog }.count <= 2
            return job(binary, busy ? "running" : "not running")
        }, done: { labels in reloadedLabels = labels; finished.signal() })
        let returned = Date().timeIntervalSince(began)
        let ended = finished.wait(timeout: .now() + 10) == .success
        check("every agent is rewritten to start the launcher",
              Daemon.agentLabels.allSatisfy { program(at($0)) == [launcher.path, binary] },
              "\(Daemon.agentLabels.map { program(at($0)) })")
        check("…the reloads left to another thread, so the launch goes on", returned < 0.4, "\(returned)s")
        check("…which load the updater and the watchdog again, the watchdog once its run ends",
              ended && reloadedLabels == Daemon.scheduledAgents, "\(reloadedLabels)")
        lock.lock()
        check("…and never the login agent, a reload of which would start a second instance",
              !printed.contains(Daemon.label), "\(printed)")
        lock.unlock()

        if failures.isEmpty { print("window: all passed") }
        else { print("window: FAILED \(failures.count): \(failures.joined(separator: "; "))") }
        return failures.isEmpty
    }

    /// The agents Settings turns on and off, read and set through the Store on a scratch
    /// home, by a copy of `install/` beside a stand-in bundle, with a stand-in launchctl
    /// that loads a plist as a file named for its label.
    static func startupAgents() async -> Bool {
        var failures: [String] = []
        func check(_ name: String, _ cond: Bool, _ detail: String) {
            if cond { print("  ok    \(name)") }
            else { print("  FAIL  \(name) \(detail)"); failures.append(name) }
        }
        print("startup agents: what the Store reads is what is installed, and its changes install it")
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("diplomat-startup-\(getpid())")
        defer { try? fm.removeItem(at: scratch) }
        let pkg = scratch.appendingPathComponent("macos"), bin = scratch.appendingPathComponent("bin")
        let home = scratch.appendingPathComponent("home"), loaded = scratch.appendingPathComponent("loaded")
        let calls = scratch.appendingPathComponent("calls")
        let hold = scratch.appendingPathComponent("hold"), held = scratch.appendingPathComponent("held")
        let binary = pkg.appendingPathComponent("Diplomat.app/Contents/MacOS/Diplomat")
        for dir in [bin, home, loaded, binary.deletingLastPathComponent()] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try? fm.copyItem(at: RepoPaths.installDir, to: pkg.appendingPathComponent("install"))
        func script(_ url: URL, _ body: String) {
            try? Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        script(binary, "exit 0")
        let launchctl = bin.appendingPathComponent("launchctl")
        script(launchctl, """
            echo "$*" >> '\(calls.path)'
            case "$1" in
              bootstrap) touch '\(loaded.path)'/"$(basename "$3" .plist)" ;;
              bootout)
                if [ -e '\(hold.path)' ]; then
                  touch '\(held.path)'
                  while [ -e '\(hold.path)' ]; do sleep 0.05; done
                fi
                rm -f '\(loaded.path)'/"${2##*/}" ;;
              print) test -e '\(loaded.path)'/"${2##*/}" ;;
            esac
            """)
        let site = Daemon.Site(home: home, installDir: pkg.appendingPathComponent("install"), bin: bin) { args in
            let p = Process()
            p.executableURL = launchctl
            p.arguments = args
            do { try p.run() } catch { return (-1, "\(error)") }
            p.waitUntilExit()
            return (p.terminationStatus, "")
        }
        func agent(_ label: String) -> [String: Any]? {
            (try? Data(contentsOf: site.plist(label))).flatMap {
                try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
            }
        }
        func log() -> [String] {
            ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        func settled(_ store: Store) async { await store.startupApplying?.value }
        let uid = getuid()
        let login = Daemon.label, watchdog = "\(Daemon.label).watchdog", updater = "\(Daemon.label).autoupdate"

        let store = Store()
        check("a headless run reads and installs none", store.startupSite == nil, "")
        store.autoUpdateHour = 6
        store.autoUpdateMinute = 0
        store.startupSite = site
        await store.refreshStartup()
        check("none installed reads all three off, the update at 06:00",
              store.startup == Daemon.Startup(), "\(store.startup)")

        store.reopenAfterCrash = true
        check("turning the watchdog on shows at once", store.reopenAfterCrash, "")
        await settled(store)
        check("…and installs the installer's agent, loaded",
              agent(watchdog)?["StartInterval"] as? Int == 300
                  && log().contains("bootstrap gui/\(uid) \(site.plist(watchdog).path)")
                  && store.reopenAfterCrash && store.startupError.isEmpty,
              "\(store.startup) \(store.startupError) \(log())")

        store.autoUpdate = true
        await settled(store)
        func time(_ label: String) -> [String: Int] {
            agent(label)?["StartCalendarInterval"] as? [String: Int] ?? [:]
        }
        check("turning updates on installs the updater at 06:00, loaded",
              time(updater) == ["Hour": 6, "Minute": 0] && store.autoUpdate
                  && log().contains("bootstrap gui/\(uid) \(site.plist(updater).path)"),
              "\(time(updater)) \(store.startup) \(store.startupError)")

        store.autoUpdateHour = 7
        store.autoUpdateMinute = 30
        await settled(store)
        check("a new time rewrites it, two quick changes ending where the last left them",
              time(updater) == ["Hour": 7, "Minute": 30]
                  && store.autoUpdateHour == 7 && store.autoUpdateMinute == 30,
              "\(time(updater)) \(store.startup) \(store.startupError)")
        store.autoUpdateHour = 99
        store.autoUpdateMinute = -5
        check("an hour past 23 is 23, a minute below 0 is 0",
              store.autoUpdateHour == 23 && store.autoUpdateMinute == 0, "\(store.startup)")
        await settled(store)
        check("…and installed so", time(updater) == ["Hour": 23, "Minute": 0], "\(time(updater))")
        store.autoUpdateHour = 7
        store.autoUpdateMinute = 30
        await settled(store)

        let fresh = Store()
        fresh.startupSite = site
        await fresh.refreshStartup()
        check("a Store that set none of them reads what is installed, the updater's time with it",
              fresh.startup == Daemon.Startup(reopenAfterCrash: true, autoUpdate: true, updateHour: 7, updateMinute: 30),
              "\(fresh.startup)")

        store.autoUpdate = false
        await settled(store)
        check("turning updates off boots the updater out and removes it",
              agent(updater) == nil && !store.autoUpdate && log().contains("bootout gui/\(uid)/\(updater)"),
              "\(store.startup) \(log())")
        check("…keeping its time for when they are turned on again",
              store.autoUpdateHour == 7 && store.autoUpdateMinute == 30, "\(store.startup)")

        var before = log().count
        store.openAtLogin = true
        await settled(store)
        let entry = agent(login)
        check("turning the login start on writes the installer's login agent, unattended",
              entry?["RunAtLoad"] as? Bool == true
                  && (entry?["EnvironmentVariables"] as? [String: String])?["DIPLOMAT_BACKGROUND"] == "1"
                  && (entry?["ProgramArguments"] as? [String])?.last == binary.path && store.openAtLogin,
              "\(entry ?? [:]) \(store.startup) \(store.startupError)")
        func changed() -> [String] { log().dropFirst(before).filter { !$0.hasPrefix("print ") } }
        check("…and loads nothing, as a load would start a second app now", changed().isEmpty, "\(changed())")
        before = log().count
        store.openAtLogin = false
        await settled(store)
        check("turning it off removes it and boots nothing out, as a bootout would end this app",
              agent(login) == nil && !store.openAtLogin && changed().isEmpty, "\(store.startup) \(changed())")

        try? fm.removeItem(at: loaded.appendingPathComponent(watchdog))
        await store.refreshStartup()
        check("a watchdog plist launchd has not loaded reads off",
              agent(watchdog) != nil && !store.reopenAfterCrash, "\(store.startup)")

        try? fm.removeItem(at: binary)
        store.reopenAfterCrash = true
        await settled(store)
        check("a change its script refuses reads back as it is, saying why",
              !store.reopenAfterCrash
                  && store.startupError == "install-watchdog.sh: Diplomat binary not found at \(binary.path)"
                      + " - build the app first (install/build-app.sh).",
              "\(store.startup) \(store.startupError)")
        script(binary, "exit 0")
        store.reopenAfterCrash = true
        await settled(store)
        check("…until one lands, which clears it", store.reopenAfterCrash && store.startupError.isEmpty,
              "\(store.startup) \(store.startupError)")

        var shown: [Bool] = []
        let watching = store.$startup.dropFirst().sink { shown.append($0.reopenAfterCrash) }
        try? Data().write(to: hold)
        store.reopenAfterCrash = false
        let deadline = Date().addingTimeInterval(30)
        while !fm.fileExists(atPath: held.path), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        store.reopenAfterCrash = true
        try? fm.removeItem(at: hold)
        await settled(store)
        watching.cancel()
        check("a change asked for while one installs is not undone by it, and is installed after it",
              shown == [false, true] && store.reopenAfterCrash && agent(watchdog) != nil
                  && fm.fileExists(atPath: loaded.appendingPathComponent(watchdog).path),
              "\(shown) \(store.startup)")

        if failures.isEmpty { print("startup agents: all passed") }
        else { print("startup agents: FAILED \(failures.count): \(failures.joined(separator: "; "))") }
        return failures.isEmpty
    }

    private static func views<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
        guard let view else { return [] }
        return [view as? T].compactMap { $0 } + view.subviews.flatMap { views(type, in: $0) }
    }

    private static func tipViews(in view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return (view.toolTip == nil ? [] : [view]) + view.subviews.flatMap(tipViews)
    }

    /// `view` in a window at the screen's origin, laid out, not ordered in.
    private static func hosted(_ view: PipelineView, store: Store, size: NSSize) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                         backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: view.environmentObject(store).frame(width: size.width, height: size.height))
        settle(w)
        return w
    }

    private static func scrollViews(in view: NSView?) -> [NSScrollView] {
        guard let view else { return [] }
        return [view as? NSScrollView].compactMap { $0 } + view.subviews.flatMap(scrollViews)
    }

    /// Lets a switch's animation finish.
    private static func settle(_ w: NSWindow) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        w.contentView?.layoutSubtreeIfNeeded()
    }

    private struct Arrow {
        let name: String
        let code: UInt16
        let char: Int
    }

    private static let leftArrow = Arrow(name: "left", code: 123, char: NSLeftArrowFunctionKey)
    private static let rightArrow = Arrow(name: "right", code: 124, char: NSRightArrowFunctionKey)
    private static let downArrow = Arrow(name: "down", code: 125, char: NSDownArrowFunctionKey)
    private static let upArrow = Arrow(name: "up", code: 126, char: NSUpArrowFunctionKey)

    private static func press(_ w: NSWindow, _ key: Arrow) {
        let chars = String(Character(UnicodeScalar(key.char)!))
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [.numericPad, .function],
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: w.windowNumber, context: nil, characters: chars,
                                               charactersIgnoringModifiers: chars, isARepeat: false,
                                               keyCode: key.code) else { continue }
            w.sendEvent(event)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        w.contentView?.layoutSubtreeIfNeeded()
    }

    /// Esc as the app routes it: a key equivalent first, then to the responders.
    private static func pressEscape(_ w: NSWindow) {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: w.windowNumber, context: nil, characters: "\u{1b}",
                                           charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)
        else { return }
        if !w.performKeyEquivalent(with: event) { w.sendEvent(event) }
        settle(w)
    }

    /// How many scroll views hold the view whose tooltip is `tip`; nil when none has it.
    private static func scrollDepth(of tip: String, in view: NSView?, depth: Int = 0) -> Int? {
        guard let view else { return nil }
        let here = depth + (view is NSScrollView ? 1 : 0)
        if view.toolTip == tip { return here }
        return view.subviews.lazy.compactMap { scrollDepth(of: tip, in: $0, depth: here) }.first
    }

    static func toolTips(in view: NSView?) -> [String] {
        guard let view else { return [] }
        return (view.toolTip.map { [$0] } ?? []) + view.subviews.flatMap { toolTips(in: $0) }
    }
}

private struct MenuHelpProbe: View {
    @State var pick = "a"
    var body: some View {
        Picker("", selection: $pick) {
            ForEach(["a", "b"], id: \.self) { s in Text(s).tag(s).help("detail \(s)") }
        }
        .pickerStyle(.menu)
    }
}

private struct TooltipProbe: View {
    let shown: Bool
    var body: some View {
        if shown { Text("probe").tooltip("probe") } else { Text("none") }
    }
}
