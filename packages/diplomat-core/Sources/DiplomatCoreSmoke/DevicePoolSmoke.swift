import Foundation
import DiplomatCore

func devicePoolSmoke() throws {
    section("device pool")
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(
        "diplomat-smoke-pool-\(UUID().uuidString)", isDirectory: true)
    let saved = ProcessInfo.processInfo.environment["DA_BASE_DIR"]
    defer {
        if let saved { setenv("DA_BASE_DIR", saved, 1) } else { unsetenv("DA_BASE_DIR") }
        try? fm.removeItem(at: base)
    }
    try fm.createDirectory(at: base, withIntermediateDirectories: true)

    unsetenv("DA_BASE_DIR")
    check(DeviceState.fileURL.path == PrivateFiles.home.path + "/.diplomat/device-allocator/state.json",
          "the daemon's own directory: \(DeviceState.fileURL.path)")
    setenv("DA_BASE_DIR", base.path, 1)
    check(DeviceState.read() == nil, "no file, no snapshot")

    try Data(#"""
    {"updatedAt":"x","daemonPid":812,"later":{"key":1},"devices":[
       {"key":"ios:A","platform":"ios","name":"iPhone","status":"ready",
        "owner":{"agentName":"e2e","ownerPid":42},"allocatedAt":1793124300000},
       {"key":"ios:B","platform":"ios","status":"free"},
       {"key":"ios:C","status":"free"}],
     "remote":{"provider":"lab","state":"on","retryAt":"2026-10-27T18:05:00.000Z","zone":"b"},
     "limits":{"followLoad":true,"max":5,"effective":3,"running":3,"held":"load is 12.3 per core","loadPerCore":12.3}}
    """#.utf8).write(to: base.appendingPathComponent("state.json"))
    let pool = DeviceState.read()
    check(pool?.devices.map(\.key) == ["ios:A", "ios:B"],
          "a row that does not decode costs only itself: \(String(describing: pool?.devices.map(\.key)))")
    check(pool?.allocatedCount == 1 && pool?.freeCount == 1, "one held, one free")
    check(pool?.devices.first?.owner == DeviceOwner(agentName: "e2e", ownerPid: 42), "who holds it")
    check(pool?.daemonPid == 812, "the daemon's pid")
    check(pool?.remote == RemoteStatus(provider: "lab", state: "on",
                                       retryAt: Date(timeIntervalSince1970: 1_793_124_300),
                                       extras: [.init(key: "zone", value: "b")]),
          "the remote pool: \(String(describing: pool?.remote))")
    check(pool?.limits == DeviceLimits(effective: 3, running: 3, held: "load is 12.3 per core"),
          "how many run, and why the next waits: \(String(describing: pool?.limits))")

    try Data("{".utf8).write(to: base.appendingPathComponent("state.json"))
    check(DeviceState.read() == nil, "a torn snapshot is none")
}
