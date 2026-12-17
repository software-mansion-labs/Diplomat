import SwiftUI
import AppKit
import DiplomatCore

/// One live line: secondary text, orange for a warning, red for a fault.
struct SettingsStatusLine: View {
    let status: SettingsStatus

    var body: some View {
        Text(verbatim: status.text).font(.system(size: 12))
            .foregroundStyle(style)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private var style: AnyShapeStyle {
        switch status.tone {
        case .normal: return AnyShapeStyle(.secondary)
        case .warn: return AnyShapeStyle(Color.orange)
        case .bad: return AnyShapeStyle(Color.red)
        }
    }
}

/// One row: its title, help, long text on demand and status lines on the left, its control
/// on the right, or under them for a wide one. A row whose `enableIf` is off is dimmed and
/// its control inert.
struct SettingsRowView: View {
    let row: SettingsModel.Row
    @Binding var expanded: Set<String>
    @EnvironmentObject var store: Store

    var body: some View {
        let enabled = SettingsRegistry.enabled(row, store)
        let spans = SettingsRegistry.spans(row, store)
        let open = expanded.contains(row.id)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 20) {
                SettingsLabel(row: row, enabled: enabled, open: open, toggleMore: toggleMore)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !spans {
                    SettingsControl(row: row).fixedSize().disabled(!enabled)
                }
            }
            if spans {
                SettingsControl(row: row).disabled(!enabled)
            }
        }
        .padding(.leading, row.nested ? SettingsMetrics.indent : 0)
        .padding(.vertical, 3)
    }

    private func toggleMore() {
        if expanded.contains(row.id) { expanded.remove(row.id) } else { expanded.insert(row.id) }
    }
}

struct SettingsLabel: View {
    let row: SettingsModel.Row
    let enabled: Bool
    let open: Bool
    let toggleMore: () -> Void
    @EnvironmentObject var store: Store

    var body: some View {
        let help = SettingsRegistry.filled(row.help, store)
        let more = open ? SettingsRegistry.filled(row.more, store) : nil
        let statuses = SettingsRegistry.statuses(row, store)
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(verbatim: row.title).font(.system(size: 13))
                    .foregroundStyle(enabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                if row.more != nil { moreButton }
            }
            if let help {
                Text(verbatim: help).font(.system(size: 12))
                    .foregroundStyle(enabled ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let more {
                Text(verbatim: more).font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(.quaternary).frame(width: 2)
                    }
                    .padding(.top, 3)
            }
            ForEach(statuses.indices, id: \.self) { i in
                SettingsStatusLine(status: statuses[i])
            }
        }
    }

    private var moreButton: some View {
        let tip = open ? "Hide the details" : "More about this setting"
        return Button(action: toggleMore) {
            Image(systemName: open ? "info.circle.fill" : "info.circle")
                .foregroundStyle(open ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(tip)
        .tooltip(tip)
    }
}

/// A row's control, from its `control` and the Store property its id binds, then its
/// `actions` as buttons.
struct SettingsControl: View {
    let row: SettingsModel.Row
    @EnvironmentObject var store: Store

    var body: some View {
        HStack(spacing: 8) {
            control
            ForEach(row.actions, id: \.id) { action in
                Button(action.label) { SettingsAction(rawValue: action.id)?.run(store) }
            }
        }
    }

    @ViewBuilder private var control: some View {
        switch row.control {
        case .toggle:
            Toggle(row.title, isOn: flag(row.id)).toggleStyle(.switch).labelsHidden().controlSize(.small)
        case .segmented:
            choicePicker.pickerStyle(.segmented).fixedSize()
        case .menu:
            choicePicker.pickerStyle(.menu).fixedSize()
        case .slider:
            SettingsSlider(row: row, value: number)
        case .number:
            SettingsNumberField(row: row, value: number)
        case .text:
            textField
        case .checks:
            HStack(spacing: 16) {
                ForEach(row.items, id: \.id) { item in
                    Toggle(item.label, isOn: flag(item.id)).toggleStyle(.checkbox)
                }
            }
        case .custom:
            if let kind = row.custom.flatMap(SettingsCustom.init(rawValue:)) {
                SettingsCustomView(kind: kind, row: row)
            }
        }
    }

    private var access: SettingAccess? { SettingsRegistry.access[row.id] }

    private func flag(_ id: String) -> Binding<Bool> {
        let a = SettingsRegistry.access[id]
        return Binding(get: { a?.bool(store) ?? false }, set: { a?.set(store, .bool($0)) })
    }

    private var number: Binding<Double> {
        let a = access
        return Binding(get: { a?.number(store) ?? 0 }, set: { a?.set(store, .number($0)) })
    }

    private var text: Binding<String> {
        let a = access
        return Binding(get: { a?.text(store) ?? "" }, set: { a?.set(store, .string($0)) })
    }

    /// The option's index, or -1 for a stored value none of them holds.
    private var choicePicker: some View {
        let options = SettingsRegistry.options(row)
        let a = access
        let choice = Binding<Int>(
            get: { a.map { a in options.firstIndex { $0.value == a.get(store) } ?? -1 } ?? -1 },
            set: { i in if options.indices.contains(i) { a?.set(store, options[i].value) } })
        return Picker(row.title, selection: choice) {
            ForEach(options.indices, id: \.self) { Text(verbatim: options[$0].label).tag($0) }
        }
        .labelsHidden()
    }

    @ViewBuilder private var textField: some View {
        let prompt = SettingsRegistry.filled(row.placeholder, store) ?? ""
        let field = TextField(row.title, text: text, prompt: Text(verbatim: prompt))
            .textFieldStyle(.roundedBorder).labelsHidden()
        if SettingsRegistry.spans(row, store) {
            field
        } else {
            field.frame(width: SettingsMetrics.fieldWidth)
        }
    }
}

/// A slider with its value beside it and what its ends mean under it. Continuous, rounded
/// to the step by hand, so it draws no tick marks.
struct SettingsSlider: View {
    let row: SettingsModel.Row
    @Binding var value: Double
    /// Bound through a computed Binding, a Slider draws no fill: it moves this instead.
    @State private var shown: Double = 0
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let range = row.range ?? 0...1
        let step = row.step ?? 1
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 1) {
            GridRow {
                Text(verbatim: SettingsRegistry.formatted(row, value))
                    .font(.system(size: 13)).monospacedDigit()
                    .foregroundStyle(enabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                    .gridColumnAlignment(.trailing)
                Slider(value: $shown, in: range)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: SettingsMetrics.sliderWidth)
                    .accessibilityLabel(row.title)
                    .accessibilityValue(SettingsRegistry.formatted(row, value))
                    .onChange(of: shown) { _, v in
                        let stepped = min(range.upperBound,
                                          ((v - range.lowerBound) / step).rounded() * step + range.lowerBound)
                        if stepped != value { value = stepped }
                    }
            }
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                HStack {
                    Text(verbatim: row.minLabel ?? "")
                    Spacer()
                    Text(verbatim: row.maxLabel ?? "")
                }
                .font(.system(size: 11))
                .foregroundStyle(enabled ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                .frame(width: SettingsMetrics.sliderWidth)
                .accessibilityHidden(true)
            }
        }
        .onAppear { shown = value }
        .onChange(of: value) { _, v in
            // The Store may hold the value it was given to its range: follow it, unless the
            // drag is already at that stop.
            if abs(shown - v) >= (row.step ?? 1) / 2 { shown = v }
        }
    }
}

/// A number in a field with a stepper beside it, then its unit, in a fixed width so the
/// fields of a page line up.
struct SettingsNumberField: View {
    let row: SettingsModel.Row
    @Binding var value: Double

    var body: some View {
        let range = row.range ?? 0...Double(Int.max)
        let held = Binding<Double>(get: { value }, set: { value = min(max($0, range.lowerBound), range.upperBound) })
        HStack(spacing: 6) {
            TextField(row.title, value: held, format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder).labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 80)
            Stepper(row.title, value: held, in: range, step: row.step ?? 1).labelsHidden()
            Text(verbatim: row.unit ?? "").font(.system(size: 13)).foregroundStyle(.secondary)
                .frame(width: 80, alignment: .leading)
        }
    }
}