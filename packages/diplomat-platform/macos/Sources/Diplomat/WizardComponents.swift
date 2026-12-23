import SwiftUI
import DiplomatCore

/// The whose-PRs segmented picker, plus the @handle caption shown for "mine".
/// Shared by the Review and Resolve-conflicts wizards, which sweep the same axis.
struct WizardTargetPicker: View {
    @Binding var target: PRTarget
    /// The authenticated viewer login; the caption is omitted while it is empty.
    let me: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker("", selection: $target) {
                ForEach(PRTarget.allCases) { t in
                    Text(t.title).tag(t)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)

            if target == .mine, !me.isEmpty {
                Text("PRs authored by @\(me)")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

/// The flashing red warning a wizard shows while the author it is aimed at is banned
/// for prompt injection. Flashes for as long as the ban stands (it clears the instant
/// they're un-banned). `detail` names what this particular wizard would do to their
/// work, which is the only part that differs between them.
struct WizardBanWarning: View {
    let login: String
    let detail: String

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 0.5)) { ctx in
            let on = Int(ctx.date.timeIntervalSince1970 * 2) % 2 == 0
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .font(.system(size: 13)).foregroundStyle(.white)
                VStack(alignment: .leading, spacing: 1) {
                    Text("@\(login) is BANNED for prompt injection")
                        .font(.caption.bold()).foregroundStyle(.white)
                    Text(detail)
                        .font(.system(size: 10)).foregroundStyle(.white.opacity(0.92))
                }
                Spacer(minLength: 0)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(on ? 0.95 : 0.5)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red, lineWidth: on ? 2.5 : 0.5))
        }
    }
}
