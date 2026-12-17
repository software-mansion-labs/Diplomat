import Foundation

/// The Settings screen as `settings.json` lays it out: pages of blocks of rows, with
/// every word the screen says. Each front-end binds a row's `id` to its own store and
/// draws the controls; see the file's `_schema` block for what each field means.
public struct SettingsModel: Decodable {
    public let pages: [Page]

    public static let macOS = "macos"
    public static let linux = "linux"

    public struct Page: Decodable, Identifiable {
        public let id: String
        public let title: String
        public let titleLinux: String?
        public let sfSymbol: String
        public let linuxGlyph: String
        public let blurb: String
        public let blocks: [Block]
    }

    public struct Block: Decodable {
        public let title: String?
        public let footer: String?
        public let rows: [Row]
    }

    public enum Control: String, Decodable {
        case toggle, segmented, menu, slider, number, text, checks, custom
    }

    /// An option's value, or one a row is compared with, as the file spells it.
    public enum Value: Decodable, Hashable, CustomStringConvertible {
        case bool(Bool)
        case number(Double)
        case string(String)

        public init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let b = try? c.decode(Bool.self) { self = .bool(b) }
            else if let n = try? c.decode(Double.self) { self = .number(n) }
            else { self = .string(try c.decode(String.self)) }
        }

        public var description: String {
            switch self {
            case .bool(let b): return String(b)
            case .number(let n): return n == n.rounded() ? String(Int(n)) : String(n)
            case .string(let s): return s
            }
        }
    }

    public struct Option: Decodable, Hashable {
        public let value: Value
        public let label: String

        public init(value: Value, label: String) {
            self.value = value
            self.label = label
        }
    }

    /// A checkbox of a `checks` row, itself a bool setting; or a button of `actions`.
    public struct Item: Decodable, Hashable {
        public let id: String
        public let label: String
    }

    /// `showIf`: the row is drawn only while setting `id` equals, or does not equal, a value.
    public struct Condition: Decodable {
        public let id: String
        public let equals: Value?
        public let notEquals: Value?

        public func holds(_ value: Value) -> Bool {
            if let equals { return value == equals }
            if let notEquals { return value != notEquals }
            return true
        }
    }

    public struct Row: Decodable, Identifiable {
        public let id: String
        public let title: String
        public let help: String?
        public let more: String?
        public let control: Control
        public let nested: Bool
        /// The bool settings that must all be on for the row to be live.
        public let enableIf: [String]
        public let showIf: Condition?
        public let platforms: [String]?
        public let keywords: [String]
        public let actions: [Item]
        public let options: [Option]?
        public let optionsFrom: String?
        /// The stored value that stands for the default, drawn as an option labelled `emptyLabel`.
        public let empty: Value?
        public let emptyLabel: String?
        public let range: ClosedRange<Double>?
        public let step: Double?
        public let format: String?
        public let minLabel: String?
        public let maxLabel: String?
        public let unit: String?
        public let placeholder: String?
        public let items: [Item]
        public let custom: String?

        private enum CodingKeys: String, CodingKey {
            case id, title, help, more, control, nested, enableIf, showIf, platforms, keywords,
                 actions, options, optionsFrom, empty, emptyLabel, range, step, format, minLabel,
                 maxLabel, unit, placeholder, items, custom
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            title = try c.decode(String.self, forKey: .title)
            help = try c.decodeIfPresent(String.self, forKey: .help)
            more = try c.decodeIfPresent(String.self, forKey: .more)
            control = try c.decode(Control.self, forKey: .control)
            nested = try c.decodeIfPresent(Bool.self, forKey: .nested) ?? false
            if let one = try? c.decode(String.self, forKey: .enableIf) {
                enableIf = [one]
            } else {
                enableIf = try c.decodeIfPresent([String].self, forKey: .enableIf) ?? []
            }
            showIf = try c.decodeIfPresent(Condition.self, forKey: .showIf)
            platforms = try c.decodeIfPresent([String].self, forKey: .platforms)
            keywords = try c.decodeIfPresent([String].self, forKey: .keywords) ?? []
            actions = try c.decodeIfPresent([Item].self, forKey: .actions) ?? []
            options = try c.decodeIfPresent([Option].self, forKey: .options)
            optionsFrom = try c.decodeIfPresent(String.self, forKey: .optionsFrom)
            empty = try c.decodeIfPresent(Value.self, forKey: .empty)
            emptyLabel = try c.decodeIfPresent(String.self, forKey: .emptyLabel)
            if let ends = try c.decodeIfPresent([Double].self, forKey: .range) {
                guard ends.count == 2, ends[0] <= ends[1] else {
                    throw DecodingError.dataCorruptedError(forKey: .range, in: c,
                        debugDescription: "\(id): range is not [lo, hi]")
                }
                range = ends[0]...ends[1]
            } else {
                range = nil
            }
            step = try c.decodeIfPresent(Double.self, forKey: .step)
            format = try c.decodeIfPresent(String.self, forKey: .format)
            minLabel = try c.decodeIfPresent(String.self, forKey: .minLabel)
            maxLabel = try c.decodeIfPresent(String.self, forKey: .maxLabel)
            unit = try c.decodeIfPresent(String.self, forKey: .unit)
            placeholder = try c.decodeIfPresent(String.self, forKey: .placeholder)
            items = try c.decodeIfPresent([Item].self, forKey: .items) ?? []
            custom = try c.decodeIfPresent(String.self, forKey: .custom)
            if let missing = Row.missing(control, options: options, optionsFrom: optionsFrom,
                                         range: range, items: items, custom: custom,
                                         empty: empty, emptyLabel: emptyLabel) {
                throw DecodingError.dataCorruptedError(forKey: .control, in: c,
                    debugDescription: "\(id): a \(control.rawValue) row needs \(missing)")
            }
        }

        /// What a row of `control` lacks to be drawn, or nil.
        private static func missing(_ control: Control, options: [Option]?, optionsFrom: String?,
                                    range: ClosedRange<Double>?, items: [Item], custom: String?,
                                    empty: Value?, emptyLabel: String?) -> String? {
            switch control {
            case .segmented, .menu:
                if (options == nil) == (optionsFrom == nil) { return "options or optionsFrom" }
                if (empty == nil) != (emptyLabel == nil) { return "empty and emptyLabel together" }
            case .slider, .number:
                if range == nil { return "range" }
            case .checks:
                if items.isEmpty { return "items" }
            case .custom:
                if custom == nil { return "custom" }
            case .toggle, .text:
                break
            }
            return nil
        }

        public func shown(on platform: String) -> Bool { platforms?.contains(platform) ?? true }

        /// Whether `query` is in the row's title, help, long text or keywords, ignoring case
        /// and diacritics. A blank query matches nothing.
        public func matches(_ query: String) -> Bool {
            let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty else { return false }
            return ([title, help, more].compactMap { $0 } + keywords).contains {
                $0.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
    }

    /// Each page with only the rows `platform` draws.
    public func pages(on platform: String) -> [Page] {
        pages.map { page in
            Page(id: page.id, title: page.title, titleLinux: page.titleLinux, sfSymbol: page.sfSymbol,
                 linuxGlyph: page.linuxGlyph, blurb: page.blurb,
                 blocks: page.blocks.map { Block(title: $0.title, footer: $0.footer,
                                                 rows: $0.rows.filter { $0.shown(on: platform) }) }
                     .filter { !$0.rows.isEmpty })
        }
    }

    /// Every `{token}` in `text`, in order.
    public static func tokens(in text: String) -> [String] {
        text.matches(of: #/\{([A-Za-z][A-Za-z0-9]*)\}/#).map { String($0.1) }
    }

    /// `text` with each `{token}` replaced by `value(token)`; one it gives nil for stays as is.
    public static func fill(_ text: String, _ value: (String) -> String?) -> String {
        text.replacing(#/\{([A-Za-z][A-Za-z0-9]*)\}/#) { m in value(String(m.1)) ?? String(m.0) }
    }
}