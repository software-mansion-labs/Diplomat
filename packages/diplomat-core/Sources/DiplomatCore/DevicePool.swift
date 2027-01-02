import Foundation

// The device allocator's pool as its daemon publishes it (`packages/device-allocator`):
// `state.json`, decoded.

public struct DeviceOwner: Decodable, Equatable, Sendable {
    public let agentName: String?
    public let ownerPid: Int?

    public init(agentName: String?, ownerPid: Int?) {
        self.agentName = agentName
        self.ownerPid = ownerPid
    }
}

public struct DeviceAllocation: Decodable, Identifiable, Equatable, Sendable {
    public let key: String
    public let platform: String
    public let name: String?
    public let version: String?
    public let apiVersion: String?
    public let handle: String?
    public let status: String
    public let owner: DeviceOwner?
    public let allocatedAt: Double?
    public let idleMs: Double?
    public let brokenReason: String?
    public let repairLog: String?
    public let format: String?
    /// `local` or `remote`. A daemon without a remote pool writes none: its rows are all
    /// local.
    public var source: String?

    public init(key: String, platform: String, name: String?, version: String?, apiVersion: String?,
                handle: String?, status: String, owner: DeviceOwner?, allocatedAt: Double?,
                idleMs: Double?, brokenReason: String?, repairLog: String?, format: String?,
                source: String? = nil) {
        self.key = key
        self.platform = platform
        self.name = name
        self.version = version
        self.apiVersion = apiVersion
        self.handle = handle
        self.status = status
        self.owner = owner
        self.allocatedAt = allocatedAt
        self.idleMs = idleMs
        self.brokenReason = brokenReason
        self.repairLog = repairLog
        self.format = format
        self.source = source
    }

    public var id: String { key }
    public var isAllocated: Bool { owner?.ownerPid != nil || status == "repairing" }
    public var isRemote: Bool { source == "remote" }
}

/// A JSON value of any shape, for the parts of the snapshot and of the daemon's
/// replies whose keys a remote-pool provider defines.
public enum JSONValue: Decodable, Equatable, Sendable {
    case string(String), number(Double), bool(Bool), null
    case array([JSONValue]), object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var string: String? {
        if case .string(let s) = self, !s.isEmpty { return s }
        return nil
    }

    /// Any value as one line: how a key the reader does not know is shown.
    public var text: String {
        switch self {
        case .string(let s): return s
        case .number(let n):
            return n == n.rounded() && abs(n) < 1e15 ? String(Int64(n)) : String(n)
        case .bool(let b): return b ? "true" : "false"
        case .null: return "—"
        case .array(let a): return a.map(\.text).joined(separator: ", ")
        case .object(let o):
            return o.keys.sorted().map { "\($0): \(o[$0]?.text ?? "")" }.joined(separator: ", ")
        }
    }
}

/// The snapshot's `remote`. Every key it does not name is kept, sorted, to be shown as
/// it stands.
public struct RemoteStatus: Equatable, Sendable {
    public struct Extra: Equatable, Hashable, Sendable {
        public let key: String
        public let value: String

        public init(key: String, value: String) {
            self.key = key
            self.value = value
        }
    }

    public let provider: String?
    /// `off`, `loading`, `error`, `on`, `signed-out`, `signing-in`,
    /// `sign-in-unanswered`, or `unknown` when the snapshot names none.
    public let state: String
    public let reason: String?
    public let url: String?
    public let loginUrl: String?
    /// With `sign-in-unanswered`: when sign-in prompts resume.
    public let retryAt: Date?
    public let extras: [Extra]

    public init(provider: String? = nil, state: String, reason: String? = nil, url: String? = nil,
                loginUrl: String? = nil, retryAt: Date? = nil, extras: [Extra] = []) {
        self.provider = provider
        self.state = state
        self.reason = reason
        self.url = url
        self.loginUrl = loginUrl
        self.retryAt = retryAt
        self.extras = extras
    }

    /// nil for `null`; any other non-object is an unreadable status, never an absent pool.
    public init?(json: JSONValue) {
        guard case .object(let o) = json else {
            if json == .null { return nil }
            self.init(state: "unknown", extras: [Extra(key: "remote", value: json.text)])
            return
        }
        var known: Set<String> = ["provider", "state", "reason", "url", "loginUrl"]
        let retryAt = o["retryAt"].flatMap(RemoteStatus.date)
        // An unparseable retryAt stays an extra, shown as it stands.
        if retryAt != nil { known.insert("retryAt") }
        self.init(provider: o["provider"]?.string,
                  state: o["state"]?.string ?? "unknown",
                  reason: o["reason"].flatMap { $0 == .null ? nil : $0.text },
                  url: o["url"]?.string,
                  loginUrl: o["loginUrl"]?.string,
                  retryAt: retryAt,
                  extras: o.keys.sorted().filter { !known.contains($0) }
                      .map { Extra(key: $0, value: o[$0]?.text ?? "") })
    }

    /// An ISO-8601 instant or epoch milliseconds.
    public static func date(_ v: JSONValue) -> Date? {
        switch v {
        case .string(let s):
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: s) { return d }
            f.formatOptions = [.withInternetDateTime]
            return f.date(from: s)
        case .number(let n) where n.isFinite && n > 0:
            return Date(timeIntervalSince1970: n / 1000)
        default:
            return nil
        }
    }
}

/// The snapshot's `limits`: how many devices the daemon has booted, and may.
/// `loadPerCore` is left undecoded, as `updatedAt` is.
public struct DeviceLimits: Decodable, Equatable, Sendable {
    public let effective: Int
    public let running: Int
    /// Why the next boot waits, or nil.
    public let held: String?

    public init(effective: Int, running: Int, held: String?) {
        self.effective = effective
        self.running = running
        self.held = held
    }

    /// Twin of `DeviceLimits.text` in deviceallocator.py.
    public var text: String {
        guard let held else {
            return "\(running) of \(effective) devices running."
        }
        if running == 0 {
            return "Nothing running, so one device may still boot. The next waits: \(held)."
        }
        return "\(running) device\(running == 1 ? "" : "s") running. The next boot waits: \(held)."
    }
}

public struct DeviceState: Decodable, Equatable, Sendable {
    public let devices: [DeviceAllocation]
    /// `updatedAt` is left undecoded: it changes on every publish and would defeat a
    /// reader's "publish only on change" guard.
    public var daemonPid: Int?
    public var remote: RemoteStatus?
    /// nil from a daemon that has none.
    public var limits: DeviceLimits?

    public init(devices: [DeviceAllocation], daemonPid: Int? = nil, remote: RemoteStatus? = nil,
                limits: DeviceLimits? = nil) {
        self.devices = devices
        self.daemonPid = daemonPid
        self.remote = remote
        self.limits = limits
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        devices = try c.decode([Lossy<DeviceAllocation>].self, forKey: .devices)
            .compactMap(\.value)
        daemonPid = ((try? c.decodeIfPresent(Double.self, forKey: .daemonPid)) ?? nil)
            .map(clampedInt)
        remote = ((try? c.decodeIfPresent(JSONValue.self, forKey: .remote)) ?? nil)
            .flatMap(RemoteStatus.init(json:))
        limits = (try? c.decodeIfPresent(DeviceLimits.self, forKey: .limits)) ?? nil
    }

    private enum CodingKeys: String, CodingKey { case devices, daemonPid, remote, limits }

    private struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    public var allocatedCount: Int { devices.filter { $0.isAllocated }.count }
    public var freeCount: Int { devices.count - allocatedCount }

    public static var fileURL: URL {
        PrivateFiles.daemonDir("device-allocator", env: "DA_BASE_DIR").appendingPathComponent("state.json")
    }

    /// nil when there is no snapshot, or one that does not decode.
    public static func read(from url: URL = fileURL) -> DeviceState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DeviceState.self, from: data)
    }
}
