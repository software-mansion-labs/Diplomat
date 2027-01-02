import SwiftUI

// Small shared UI atoms: one definition each, so two screens, or two apps, cannot drift
// in font size, opacity or colour.

/// The recurring rounded icon tile: a bold white SF Symbol on a tinted rounded
/// rectangle. `size` 22 is the row variant (font 11 / radius 5); 26 is the grid-card
/// variant (font 13 / radius 6); 15 is the one-line row variant (font 8 / radius 4).
/// Pass any opacity baked into `tint`.
public struct IconBadge: View {
    let symbol: String
    let tint: Color
    let size: CGFloat

    public init(symbol: String, tint: Color, size: CGFloat = 22) {
        self.symbol = symbol
        self.tint = tint
        self.size = size
    }

    public var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size >= 26 ? 13 : size >= 22 ? 11 : 8, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(tint)
            .clipShape(RoundedRectangle(cornerRadius: size >= 26 ? 6 : size >= 22 ? 5 : 4))
    }
}

/// The collapsible-section header: chevron, optional leading glyph, caps title,
/// count capsule, optional trailing caption. Tapping anywhere toggles `expanded`
/// with the shared ease-in-out.
public struct SectionHeader: View {
    let title: String
    let count: Int
    @Binding var expanded: Bool
    let countTint: Color
    let icon: String?
    let iconTint: Color
    let caption: String?

    public init(title: String, count: Int, expanded: Binding<Bool>, countTint: Color = .secondary,
                icon: String? = nil, iconTint: Color = .secondary, caption: String? = nil) {
        self.title = title
        self.count = count
        self._expanded = expanded
        self.countTint = countTint
        self.icon = icon
        self.iconTint = iconTint
        self.caption = caption
    }

    public var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary).frame(width: 9)
                if let icon {
                    Image(systemName: icon).font(.system(size: 9)).foregroundStyle(iconTint)
                }
                Text(title).font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary).kerning(0.5)
                CountPill(count: count, tint: countTint)
                if let caption {
                    Text(caption).font(.system(size: 9)).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A count in a small capsule; `.secondary` renders the neutral gray one.
public struct CountPill: View {
    let count: Int
    let tint: Color

    public init(count: Int, tint: Color = .secondary) {
        self.count = count
        self.tint = tint
    }

    public var body: some View {
        Text("\(count)").font(.system(size: 9).monospacedDigit())
            .foregroundStyle(tint)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Capsule().fill((tint == .secondary ? Color.gray : tint).opacity(0.15)))
    }
}

/// A small button drawn by SwiftUI alone, so a headless `ImageRenderer` snapshot shows it.
public struct ActionChip: View {
    let symbol: String?
    let text: String
    let tint: Color
    let enabled: Bool
    let action: () -> Void

    public init(symbol: String? = nil, text: String, tint: Color, enabled: Bool = true,
                action: @escaping () -> Void) {
        self.symbol = symbol
        self.text = text
        self.tint = tint
        self.enabled = enabled
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .semibold)) }
                Text(text).font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 6).padding(.vertical, 2.5)
            .background(RoundedRectangle(cornerRadius: 5).fill(tint.opacity(0.12)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .fixedSize()
    }
}

/// A screen's heading: glyph, title, a count pill or a caption, the caller's `trailing`
/// controls and, given an `isPresented` to clear, Done.
public struct ScreenHeader<Trailing: View>: View {
    let symbol: String
    let title: String
    let count: Int?
    let caption: String?
    let isPresented: Binding<Bool>?
    let trailing: () -> Trailing

    public init(symbol: String, title: String, count: Int? = nil, caption: String? = nil,
                isPresented: Binding<Bool>? = nil,
                @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.symbol = symbol
        self.title = title
        self.count = count
        self.caption = caption
        self.isPresented = isPresented
        self.trailing = trailing
    }

    public var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(title).font(.subheadline.bold())
            if let count { CountPill(count: count) }
            if let caption {
                Text(caption).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer()
            trailing()
            if let isPresented {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { isPresented.wrappedValue = false }
                } label: {
                    Text("Done").bold()
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)
            }
        }
    }
}

/// A left-to-right flow layout that wraps to the next line when the row is full: SwiftUI
/// has no built-in wrapping stack.
public struct FlowLayout: Layout {
    let spacing: CGFloat

    public init(spacing: CGFloat = 4) { self.spacing = spacing }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var rowWidth: CGFloat = 0, rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0, totalHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            // Wrap: this subview would overflow the current row.
            if rowWidth > 0, rowWidth + spacing + size.width > maxWidth {
                totalWidth = max(totalWidth, rowWidth)
                totalHeight += rowHeight + spacing
                rowWidth = 0
                rowHeight = 0
            }
            rowWidth += (rowWidth > 0 ? spacing : 0) + size.width
            rowHeight = max(rowHeight, size.height)
        }
        totalWidth = max(totalWidth, rowWidth)
        totalHeight += rowHeight
        return CGSize(width: totalWidth, height: totalHeight)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                       proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// One grid-cell card: icon badge, title/subtitle, and a caller-supplied trailing
/// view. A real Button, for keyboard focus, the VoiceOver button trait and pressed
/// feedback.
public struct GridCard<Trailing: View>: View {
    let systemImage: String
    let title: String
    let subtitle: String
    let tint: Color
    let selected: Bool
    let action: () -> Void
    let trailing: () -> Trailing

    public init(systemImage: String, title: String, subtitle: String, tint: Color, selected: Bool,
                action: @escaping () -> Void, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.systemImage = systemImage
        self.title = title
        self.subtitle = subtitle
        self.tint = tint
        self.selected = selected
        self.action = action
        self.trailing = trailing
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                IconBadge(symbol: systemImage, tint: tint, size: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.caption.bold()).lineLimit(1)
                    Text(subtitle).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 2)
                trailing()
            }
            .padding(7)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? tint.opacity(0.16) : Color.gray.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(selected ? tint : .clear, lineWidth: 1.2)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Spawn-wizard chrome

// The pieces of a wizard's layout: a title, contextual rows, a SPAWN button, a status
// line. Each is a concrete little View, deliberately not a generic scaffold: SwiftUI
// type-checks a ViewBuilder body as one expression, so a clever wrapper that builds
// locally can still time out on a CI runner.

/// A wizard's heading: the tool's glyph in its tint, then the name.
public struct WizardTitle: View {
    let systemImage: String
    let title: String
    let tint: Color

    public init(systemImage: String, title: String, tint: Color) {
        self.systemImage = systemImage
        self.title = title
        self.tint = tint
    }

    public var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage).foregroundStyle(tint)
            Text(title).font(.subheadline.bold())
            Spacer()
        }
    }
}

/// The grey explainer paragraph under a wizard's heading or a toggle.
public struct WizardBlurb: View {
    let text: String

    public init(_ text: String) { self.text = text }

    public var body: some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The monospaced line under SPAWN that reports what the click did.
public struct WizardStatusLine: View {
    let message: String

    public init(_ message: String) { self.message = message }

    public var body: some View {
        Text(message)
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One boxed text field with a leading glyph.
public struct WizardTextField: View {
    let systemImage: String
    let placeholder: String
    @Binding var text: String

    public init(systemImage: String, placeholder: String, text: Binding<String>) {
        self.systemImage = systemImage
        self.placeholder = placeholder
        self._text = text
    }

    public var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage).font(.caption2).foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.callout)
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.1)))
    }
}

/// A scope-escalating checkbox: highlighted because ticking it lets the swarm
/// change code or GitHub state, well beyond the default read-only run. The box
/// deepens and its border thickens while on.
///
/// `fill` is the only difference a wizard may make. The alphas are deliberately NOT a
/// parameter: a toggle that reads fainter than its neighbour is drift, not design.
public struct EscalationToggle: View {
    @Binding var isOn: Bool
    let systemImage: String
    let title: String
    let help: String
    let fill: Color

    public init(isOn: Binding<Bool>, systemImage: String, title: String, help: String,
                fill: Color = .orange) {
        self._isOn = isOn
        self.systemImage = systemImage
        self.title = title
        self.help = help
        self.fill = fill
    }

    public var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 6) {
                Image(systemName: systemImage).foregroundStyle(.orange)
                Text(title).font(.caption.bold())
                Spacer(minLength: 0)
            }
        }
        .toggleStyle(.checkbox)
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 7).fill(fill.opacity(isOn ? 0.28 : 0.14)))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(.orange.opacity(isOn ? 0.9 : 0.5),
                                                          lineWidth: isOn ? 1.4 : 1))
        .tooltip(help)
    }
}

// MARK: - Settings chrome

/// A small state token: an optional glyph and a word, in a tint that carries the
/// state on its own. Used for what a card reports rather than sets.
public struct StatusPill: View {
    let text: String
    let tint: Color
    let symbol: String?

    public init(text: String, tint: Color, symbol: String? = nil) {
        self.text = text
        self.tint = tint
        self.symbol = symbol
    }

    public var body: some View {
        HStack(spacing: 3) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 8, weight: .bold))
            }
            Text(text).font(.system(size: 9, weight: .bold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.14)))
    }
}

/// A ✓/✗ token for one part of a whole: green when present, red when missing.
public struct MarkChip: View {
    let label: String
    let ok: Bool

    public init(label: String, ok: Bool) {
        self.label = label
        self.ok = ok
    }

    public var body: some View {
        HStack(spacing: 2) {
            Image(systemName: ok ? "checkmark" : "xmark").font(.system(size: 7, weight: .black))
            Text(label).font(.system(size: 9, weight: .semibold))
        }
        .foregroundStyle(ok ? Color.green : Color.red)
        .padding(.horizontal, 5).padding(.vertical, 2)
        .background(Capsule().fill((ok ? Color.green : Color.red).opacity(0.12)))
    }
}

/// One card of settings: a tinted glyph, a caps title, an optional state pill, and
/// the rows under them on a soft card.
///
/// `pill` is a concrete optional rather than a second `@ViewBuilder` — one builder per
/// container is what keeps the SwiftUI type-checker inside its time budget on a CI
/// runner, the same constraint the wizard chrome above is shaped by.
public struct SettingsCard<Content: View>: View {
    let symbol: String
    let title: String
    let tint: Color
    let pill: StatusPill?
    let content: () -> Content

    public init(symbol: String, title: String, tint: Color = .secondary, pill: StatusPill? = nil,
                @ViewBuilder content: @escaping () -> Content) {
        self.symbol = symbol
        self.title = title
        self.tint = tint
        self.pill = pill
        self.content = content
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 9, weight: .bold)).foregroundStyle(tint)
                    .frame(width: 17, height: 17)
                    .background(RoundedRectangle(cornerRadius: 5).fill(tint.opacity(0.16)))
                // Verbatim: a title can be another party's text.
                Text(verbatim: title).font(.system(size: 10, weight: .heavy)).kerning(0.6)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                pill
            }
            VStack(alignment: .leading, spacing: 10) { content() }
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.gray.opacity(0.11)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.gray.opacity(0.22), lineWidth: 1))
    }
}

/// One setting: its name, the control that sets it, and — under both — an optional
/// one-line summary.
public struct SettingRow<Control: View>: View {
    let title: String
    let summary: String?
    let stacked: Bool
    let control: () -> Control

    /// `stacked` puts the control under the title instead of beside it — for the wide ones
    /// (a text field, a segmented picker) that have no room in a trailing slot.
    public init(title: String, summary: String? = nil, stacked: Bool = false,
                @ViewBuilder control: @escaping () -> Control) {
        self.title = title
        self.summary = summary
        self.stacked = stacked
        self.control = control
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if stacked {
                Text(title).font(.system(size: 11, weight: .semibold))
                control()
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title).font(.system(size: 11, weight: .semibold))
                    Spacer(minLength: 8)
                    control()
                }
            }
            // Under the control either way: half of these lines report what the
            // control currently resolves to (which handle is in force, where `cd`
            // will land), and a consequence reads wrong above its cause.
            if let summary {
                Text(summary).font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }
}

/// A slider with the value in a badge beside it and the two ends of the range named
/// underneath.
public struct SliderSetting: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let badge: String
    let minLabel: String
    let maxLabel: String
    let tint: Color

    /// `label` is the row's title, drawn by the row, so the slider has no name of its own.
    /// `step`: the stops the setting is meaningful in, drawn as ticks. `badge`: the current
    /// value, already formatted — "4 tasks", "20.0%".
    public init(label: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double,
                badge: String, minLabel: String, maxLabel: String, tint: Color = .accentColor) {
        self.label = label
        self._value = value
        self.range = range
        self.step = step
        self.badge = badge
        self.minLabel = minLabel
        self.maxLabel = maxLabel
        self.tint = tint
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 8) {
                // Held to its own height: a Slider takes any height it is offered, and
                // stretches its card to fill a column shorter than the one beside it.
                Slider(value: $value, in: range, step: step)
                    .controlSize(.small).tint(tint)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(label)
                    .accessibilityValue(badge)
                Text(badge).font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(tint)
                    .frame(minWidth: 52, alignment: .trailing)
                    .accessibilityHidden(true)
            }
            HStack {
                Text(minLabel).font(.system(size: 9)).foregroundStyle(.secondary)
                Spacer()
                Text(maxLabel).font(.system(size: 9)).foregroundStyle(.secondary)
            }
            .accessibilityHidden(true)
        }
    }
}

/// A single horizontal bar split between two quantities: Telemetry's repo share of
/// the machine's tokens, a machine's CPU and RAM use against what is left.
public struct SplitBar: View {
    let left: Double
    let right: Double
    let leftColor: Color
    let rightColor: Color

    public init(left: Double, right: Double, leftColor: Color, rightColor: Color) {
        self.left = left
        self.right = right
        self.leftColor = leftColor
        self.rightColor = rightColor
    }

    public var body: some View {
        GeometryReader { geo in
            let total = max(0, left) + max(0, right)
            let split = total > 0 ? geo.size.width * max(0, left) / total : 0
            HStack(spacing: 0) {
                Rectangle().fill(leftColor).frame(width: split)
                Rectangle().fill(rightColor.opacity(0.45))
            }
            .clipShape(RoundedRectangle(cornerRadius: 5))
        }
    }
}

/// Chart axis labels, one styling for every tick on every hand-drawn chart.
/// `.foregroundColor` (not `.foregroundStyle`) so this stays a `Text`, which is what
/// `GraphicsContext.draw(_:at:)` takes.
public func axisText(_ s: String) -> Text {
    Text(s).font(.system(size: 8)).foregroundColor(Color(white: 0.55))
}

extension View {
    /// The card around a grouped block: padded content on a soft rounded tint. `fill` is the
    /// whole colour, opacity included.
    public func cardChrome(fill: Color = .gray.opacity(0.07), padding: CGFloat = 7) -> some View {
        self.padding(padding)
            .background(RoundedRectangle(cornerRadius: 8).fill(fill))
    }

    /// Wrap a wizard body in a ScrollView.
    ///
    /// `scrolls: false` is the headless renderer's escape hatch: `ImageRenderer`
    /// cannot render ScrollView content, so a snapshot of a scrolling wizard comes
    /// out blank.
    @ViewBuilder
    public func wizardScroll(_ scrolls: Bool) -> some View {
        Group {
            if scrolls { ScrollView { self } } else { self }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// The hover tooltip, in place of SwiftUI's `.help`, which reads its text out of the
    /// view graph on AppKit's hover timer and crashes the app once the hovered view is
    /// gone (#238). An NSView's `toolTip` is a plain string that leaves with its view.
    public func tooltip(_ text: String) -> some View { modifier(Tooltip(text: text)) }
}

extension EnvironmentValues {
    /// Set under `ImageRenderer`, which draws an AppKit-backed view as a placeholder box.
    public var isImageRendering: Bool {
        get { self[ImageRenderingKey.self] }
        set { self[ImageRenderingKey.self] = newValue }
    }
}

private struct ImageRenderingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The instant a render draws "now" at, so its ages and chart axes come out the same
    /// on every run; nil in the app.
    public var renderNow: Date? {
        get { self[RenderNowKey.self] }
        set { self[RenderNowKey.self] = newValue }
    }
}

private struct RenderNowKey: EnvironmentKey {
    static let defaultValue: Date? = nil
}

private struct Tooltip: ViewModifier {
    let text: String
    @Environment(\.isImageRendering) private var isImageRendering

    func body(content: Content) -> some View {
        content
            .overlay {
                if !isImageRendering { AppKitTooltip(text: text).allowsHitTesting(false) }
            }
            .accessibilityHint(text)
    }
}

private struct AppKitTooltip: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let tip = text.isEmpty ? nil : text
        if view.toolTip != tip { view.toolTip = tip }
    }
}
