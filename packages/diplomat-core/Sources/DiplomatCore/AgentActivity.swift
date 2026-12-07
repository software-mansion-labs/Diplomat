import Foundation

/// Tells a *running* agent CLI session apart from one that has finished its turn and is
/// idling at the prompt ("awaiting input"). Pure & data-light so it's unit-tested and
/// shared verbatim; the front-end feeds it the session's visible terminal buffer.
///
/// The signal is the CLI's own live status bar: while a turn is in flight it shows an
/// interrupt hint (alongside the working spinner); the instant the turn ends and it
/// returns to the prompt, that hint is gone. So the presence of the interrupt hint *on
/// the live status bar* means busy; its absence means the agent is waiting on the user.
public enum AgentActivity {
    /// The interrupt hint a CLI renders only while a turn is actively running — one
    /// spelling per runner. Claude Code writes "esc to interrupt", OpenCode "esc
    /// interrupt", and Hermes "Ctrl+C to interrupt…". No string here contains another,
    /// so a pane is read against all of them: nothing can ask a pane which CLI drew it,
    /// and a runner missing from this list is one whose agents read as idle the whole
    /// time they work — their bays go back to the task cap and the monitors dispatch
    /// over the top of them.
    public static let busyMarkers = ["esc to interrupt", "esc interrupt",
                                     "ctrl+c to interrupt"]

    /// How many non-empty lines up from the bottom to inspect. The live status/hint bar is
    /// always the last line or two; scanning only this tail avoids matching the very same
    /// hint left behind in scrollback from an earlier turn (which would falsely read busy).
    public static let scannedTailLines = 5

    /// True when the visible buffer shows the CLI actively working (its interrupt hint is
    /// on the live status bar). False ⇒ the turn ended and it's back at the prompt, i.e.
    /// awaiting input.
    public static func looksBusy(_ visible: String) -> Bool {
        let lines = visible
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.suffix(scannedTailLines).contains { line in
            let lower = line.lowercased()
            return busyMarkers.contains { lower.contains($0) }
        }
    }

    /// A Claude Code screen that waits for a human before the agent's first turn can
    /// start. Python twin: `apiwatch.first_run_screen`.
    public enum FirstRunScreen: String, Sendable {
        /// The per-folder, per-account trust prompt. Its cursor starts on "No, exit", and
        /// Down then Enter answers yes; a typed "2" does nothing.
        case trust
        /// The theme picker of an account that never finished Claude Code's first run.
        case setup

        /// How the operator is told which screen it is: "at Claude Code's <phrase>".
        public var phrase: String { self == .trust ? "trust prompt" : "first-run setup" }
    }

    /// How many non-empty lines up from the bottom a first-run marker may sit: the setup
    /// heading is about twenty above the picker's last line.
    public static let firstRunTailLines = 30

    static let firstRunMarkers: [(FirstRunScreen, String)] = [
        (.trust, squeezed("Yes, I trust this folder")),
        (.setup, squeezed("Choose the text style that looks best with your terminal")),
    ]

    /// The first-run screen `visible` shows, if any. Whitespace is dropped before
    /// matching, so a marker a narrow pane wrapped still matches. A screen showing the
    /// interrupt hint is a working agent, and a marker on it is scrollback.
    public static func firstRunScreen(in visible: String) -> FirstRunScreen? {
        guard !looksBusy(visible) else { return nil }
        let plain = visible.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", with: "",
                                                 options: .regularExpression)
        let lines = plain.split(whereSeparator: \.isNewline)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let text = squeezed(lines.suffix(firstRunTailLines).joined())
        return firstRunMarkers.first { text.contains($0.1) }?.0
    }

    private static func squeezed(_ text: String) -> String {
        text.lowercased().filter { !$0.isWhitespace }
    }
}
