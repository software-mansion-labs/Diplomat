import AppKit
import SwiftUI
import DiplomatCore

/// Headless self-test of the Settings screen, driven by `DIPLOMAT_SETTINGS_TEST=1`: that
/// `settings.json` and `SettingsRegistry` name the same settings, editors, option lists,
/// tokens, formats and actions, both ways; that every row's control reads and writes its
/// Store property within the range the file gives it; that every page builds, dims what
/// its switches turn off, and that search finds a row by any of its words.
/// A scratch config.json; nothing else outside the process is touched.
///
///     DIPLOMAT_SETTINGS_TEST=1 swift run Diplomat
@MainActor
enum SettingsTest {
    static func run() -> Bool {
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            print(ok ? "  ok    \(name)" : "  FAIL  \(name) \(detail())")
            if !ok { failures.append(name) }
        }
        guard let file = try? CoreAssets.settings() else {
            print("settings: FAILED, settings.json unreadable: \(CoreAssets.firstFailure ?? "?")")
            return false
        }
        let pages = file.pages(on: SettingsRegistry.platform)
        let rows = pages.flatMap { $0.blocks.flatMap(\.rows) }
        let store = Store()

        print("settings: settings.json against the registry")
        let bound = Set(rows.filter { $0.control != .custom && $0.control != .checks }.map(\.id)
                        + rows.flatMap { $0.items.map(\.id) })
        let access = Set(SettingsRegistry.access.keys)
        check("every row and checkbox binds a Store property", bound.subtracting(access).isEmpty,
              "\(bound.subtracting(access).sorted())")
        check("…and the registry binds none the file has no row or checkbox for",
              access.subtracting(bound).isEmpty, "\(access.subtracting(bound).sorted())")
        func same(_ name: String, _ inFile: [String], _ handled: [String]) {
            let f = Set(inFile), h = Set(handled)
            check(name, f == h, "file only: \(f.subtracting(h).sorted()), handled only: \(h.subtracting(f).sorted())")
        }
        same("every custom editor the file names is drawn, and none it does not",
             rows.compactMap(\.custom), SettingsCustom.allCases.map(\.rawValue))
        same("every optionsFrom is supplied, and none unnamed",
             rows.compactMap(\.optionsFrom), SettingsOptions.allCases.map(\.rawValue))
        let texts = pages.flatMap { page in
            [page.blurb] + page.blocks.flatMap { block in
                [block.title, block.footer].compactMap { $0 }
                    + block.rows.flatMap { [$0.title, $0.help, $0.more, $0.placeholder].compactMap { $0 } }
            }
        }
        same("every {token} is filled in, and none unused",
             texts.flatMap(SettingsModel.tokens(in:)), SettingsToken.allCases.map(\.rawValue))
        same("every named format is drawn, and none unused",
             rows.compactMap(\.format).filter { !$0.contains("{") }, SettingsFormat.allCases.map(\.rawValue))
        same("every action is run, and none unused",
             rows.flatMap(\.actions).map(\.id), SettingsAction.allCases.map(\.rawValue))
        let rowIDs = Set(rows.map(\.id))
        check("every row status line is a row's",
              Set(SettingsRegistry.statuses.keys).isSubset(of: rowIDs),
              "\(Set(SettingsRegistry.statuses.keys).subtracting(rowIDs).sorted())")
        check("every page state line is a page's",
              Set(SettingsRegistry.pageStates.keys).isSubset(of: Set(pages.map(\.id))),
              "\(Set(SettingsRegistry.pageStates.keys).subtracting(pages.map(\.id)).sorted())")
        func isBool(_ id: String) -> Bool {
            if case .bool? = SettingsRegistry.access[id]?.get(store) { return true }
            return false
        }
        let badEnable = rows.flatMap(\.enableIf).filter { !isBool($0) }
        check("every enableIf names a switch", badEnable.isEmpty, "\(badEnable)")
        let badShow = rows.compactMap(\.showIf).filter { SettingsRegistry.access[$0.id] == nil }.map(\.id)
        check("every showIf names a bound setting", badShow.isEmpty, "\(badShow)")
        let empty = SettingsOptions.allCases.filter { $0.options.isEmpty }
        check("every option list has options", empty.isEmpty, "\(empty)")
        let noSymbol = pages.filter { NSImage(systemSymbolName: $0.sfSymbol, accessibilityDescription: nil) == nil }
        check("every page's symbol is an SF Symbol", noSymbol.isEmpty, "\(noSymbol.map(\.sfSymbol))")

        print("settings: each control reads and writes its property")
        func kind(_ v: SettingsModel.Value) -> String {
            switch v { case .bool: return "bool"; case .number: return "number"; case .string: return "string" }
        }
        var wrongKind: [String] = [], bounced: [String] = []
        for row in rows {
            guard let a = SettingsRegistry.access[row.id] else { continue }
            let was = a.get(store)
            var tries: [SettingsModel.Value] = []
            switch row.control {
            case .toggle:
                if kind(was) != "bool" { wrongKind.append(row.id) }
                tries = [.bool(false), .bool(true)]
            case .slider, .number:
                if kind(was) != "number" { wrongKind.append(row.id) }
                if let r = row.range { tries = [.number(r.lowerBound), .number(r.upperBound)] }
            case .text:
                if kind(was) != "string" { wrongKind.append(row.id) }
                tries = [.string("settings-test")]
            case .segmented, .menu:
                let options = SettingsRegistry.options(row)
                if options.contains(where: { kind($0.value) != kind(was) }) { wrongKind.append(row.id) }
                tries = options.map(\.value)
            case .checks, .custom:
                continue
            }
            for v in tries {
                a.set(store, v)
                if a.get(store) != v { bounced.append("\(row.id)=\(v)→\(a.get(store))") }
            }
            a.set(store, was)
        }
        for item in rows.flatMap(\.items) {
            guard let a = SettingsRegistry.access[item.id] else { continue }
            let was = a.bool(store)
            a.set(store, .bool(!was))
            if a.bool(store) == was { bounced.append(item.id) }
            a.set(store, .bool(was))
        }
        check("each row's property holds the kind of value its control writes", wrongKind.isEmpty, "\(wrongKind)")
        check("…and keeps every option and both ends of the file's range as written",
              bounced.isEmpty, "\(bounced)")

        print("settings: formats and lines")
        let hours = SettingsFormat.hours, minutes = SettingsFormat.minutes
        check("hours read as days from 2 days on, when whole",
              hours.text(72) == "3 d" && hours.text(36) == "36 h" && hours.text(50) == "50 h")
        check("minutes read as hours when whole", minutes.text(120) == "2 h" && minutes.text(90) == "90 min")
        if let row = rows.first(where: { $0.format == SettingsFormat.minutes.rawValue && $0.minLabel != nil }) {
            check("a minutes slider at 0 reads its minLabel",
                  SettingsRegistry.formatted(row, 0) == row.minLabel, SettingsRegistry.formatted(row, 0))
        }
        store.commsEnabled = true
        store.commsError = "invalid_auth"
        check("a failing Slack check is a red line under its switch",
              SettingsStatuses.comms(store) == [SettingsStatus(text: "Failing: invalid_auth", tone: .bad)])
        store.commsEnabled = false
        check("…and none while Slack is not watched", SettingsStatuses.comms(store).isEmpty)
        store.commsError = nil
        store.unaddressedReviews = 2
        check("owed reviews are an orange line",
              SettingsStatuses.reviewCounts(store) == [SettingsStatus(text: "2 reviews owed, retrying", tone: .warn)])
        store.unaddressedReviews = 0
        store.updateState = .failed("boom")
        check("a failed update is a red line", SettingsStatuses.update(store).first?.tone == .bad
              && SettingsStatuses.update(store).first?.text == "Update failed: boom")
        store.updateState = nil
        let fixer = store.prAutofixEnabled
        store.prAutofixEnabled = true
        store.autofixPollError = "HTTP 502"
        check("failing GitHub polls are red, under the fixer's switch and on the page",
              SettingsStatuses.autofixPoll(store).first?.tone == .bad && SettingsStatuses.workPage(store)?.tone == .bad)
        store.autofixPollError = nil
        store.prAutofixEnabled = fixer

        print("settings: search")
        func found(_ q: String) -> [String] { SettingsRegistry.search(q, store).flatMap { $0.rows.map(\.id) } }
        check("a word of a title finds its row, whatever its case and accents",
              found("MEMORY").contains("minFreeMemoryPct") && found("mémory") == found("memory"))
        check("a keyword alone finds its row", found("GH_TOKEN") == ["agentToken"])
        if let more = rows.first(where: { $0.id == "pipelineMerge" })?.more, more.contains("second pair of eyes") {
            check("words only in the long text find the row", found("second pair of eyes") == ["pipelineMerge"])
        }
        let runner = store.agentRunner
        store.agentRunner = .opencode
        check("a row its showIf hides is not offered", !found("Config folders you signed in under").contains("claudeAccounts"))
        store.agentRunner = .claude
        check("…and is once it shows", found("Config folders you signed in under").contains("claudeAccounts"))
        store.agentRunner = runner
        check("a blank search finds nothing", found("  ").isEmpty)
        check("the auto-fix banner opens the page of the fixer's switch", SettingsView.autofixPage == "work")

        print("settings: every page builds")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: MainRoot.width, height: 4000),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        func show(_ view: SettingsView) {
            window.contentView = NSHostingView(rootView: view.environmentObject(store))
            settle()
        }
        func settle() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        func views<T: NSView>(_ view: NSView? = nil) -> [T] {
            guard let view = view ?? window.contentView else { return [] }
            return [view as? T].compactMap { $0 } + view.subviews.flatMap { views($0) as [T] }
        }
        var bare: [String] = []
        for page in pages {
            show(SettingsView(isPresented: .constant(true), page: page.id))
            let toggles = page.blocks.flatMap(\.rows).filter { $0.control == .toggle && SettingsRegistry.visible($0, store) }
            let switches: [NSSwitch] = views()
            if switches.count < toggles.count { bare.append("\(page.id): \(switches.count) of \(toggles.count)") }
        }
        check("each page draws a switch for every toggle it shows", bare.isEmpty, "\(bare)")
        let sidebar: [NSSearchField] = views()
        check("…under a search field", sidebar.count == 1 && sidebar.first?.placeholderString == SettingsView.searchPrompt)

        let wasOn = store.pipelineEnabled
        store.pipelineEnabled = false
        show(SettingsView(isPresented: .constant(true), page: "pipeline"))
        let offSwitches: [NSSwitch] = views()
        let liveOff = offSwitches.filter(\.isEnabled).count
        store.pipelineEnabled = true
        settle()
        let onSwitches: [NSSwitch] = views()
        print("  Pipeline page switches live with it off \(liveOff) of \(offSwitches.count), on \(onSwitches.filter(\.isEnabled).count) of \(onSwitches.count)")
        check("Pipeline off leaves only its own switch live; on, every one",
              liveOff == 1 && onSwitches.count > 1 && onSwitches.allSatisfy(\.isEnabled))
        func fixScopes() -> [Bool] {
            (views() as [NSSegmentedControl]).filter {
                $0.segmentCount == 3 && (0..<3).map($0.label(forSegment:)) == ["Mine", "Contributors", "Everyone"]
            }.map(\.isEnabled)
        }
        let fixWas = store.pipelineFix
        store.pipelineFix = false
        settle()
        let scopeOff = fixScopes()
        store.pipelineFix = true
        settle()
        let scopeOn = fixScopes()
        check("Whose issues draws Mine, Contributors and Everyone, dimmed while Open fix PRs is off",
              scopeOff == [false] && scopeOn == [true], "\(scopeOff), \(scopeOn)")
        store.pipelineFix = fixWas
        store.pipelineEnabled = wasOn

        print("settings: the token agents use")
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("diplomat-settings-test-\(getpid())")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let config = scratch.appendingPathComponent("config.json")
        let keptConfig = ProcessInfo.processInfo.environment["DIPLOMAT_CONFIG"]
        setenv("DIPLOMAT_CONFIG", config.path, 1)
        store.writesConfig = true
        store.agentTokenKeychainItem = "diplomat-agent-gh"
        let saved = (try? JSONSerialization.jsonObject(with: Data(contentsOf: config))) as? [String: Any]
        check("a Keychain item named is saved to config.json",
              saved?[AppConfig.agentTokenKeychainItemKey] as? String == "diplomat-agent-gh"
                  && AppConfig.agentTokenKeychainItem == "diplomat-agent-gh")
        show(SettingsView(isPresented: .constant(true), page: "agents"))
        func tokenChoice() -> Int? {
            (views() as [NSSegmentedControl]).first {
                $0.segmentCount == 2 && $0.label(forSegment: 0) == SettingsEditorText.ghLogin
            }?.selectedSegment
        }
        let withItem = tokenChoice()
        store.agentTokenKeychainItem = ""
        show(SettingsView(isPresented: .constant(true), page: "agents"))
        let without = tokenChoice()
        check("…and the editor shows a Keychain item while one is named, gh's login while none is",
              withItem == 1 && without == 0, "\(String(describing: withItem)), \(String(describing: without))")
        check("…and none named is saved as none", AppConfig.agentTokenKeychainItem.isEmpty)
        store.writesConfig = false
        if let keptConfig { setenv("DIPLOMAT_CONFIG", keptConfig, 1) } else { unsetenv("DIPLOMAT_CONFIG") }
        window.close()

        print(failures.isEmpty ? "settings: all passed" : "settings: \(failures.count) FAILED")
        return failures.isEmpty
    }
}