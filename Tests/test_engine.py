#!/usr/bin/env python3
"""Run only BatteryGuard state/percentage logic with memory-only, simulated peripherals.
Usage: python3 Tests/test_engine.py [path/to/main.swift] [case ...]
Requires Apple's Swift compiler. Never executes the normal application entry point.
"""
from pathlib import Path
from tempfile import TemporaryDirectory
from concurrent.futures import ThreadPoolExecutor
import re
import subprocess
import sys

WORK = Path(__file__).resolve().parent


def extract(source, name):
    """Select only top-level declarations, never the app's main or side-effect wrappers."""
    pat = rf"^(?:@MainActor\s+)?(?:final class|enum|struct|class) {name}\b.*?^\}}"
    found = re.findall(pat, source, re.S | re.M)
    if len(found) != 1:
        raise RuntimeError(f'Expected exactly one {name} declaration')
    return found[0]


def parser_probes(source):
    """Keep the production source-selection loop and health JSON decoder with local fixtures."""
    reader = extract(source, "BatteryReader")
    loop = reader[reader.index("        for src in list {"):].replace(
        "IOPSGetPowerSourceDescription(snap, src)?.takeUnretainedValue()", "src")
    loop = re.sub(r'kIOPS([A-Za-z]+)',r'"\1"',loop)
    health = extract(source,"SystemHealthReader").replace("enum SystemHealthReader", "enum FixtureHealth")
    health = health.replace("func maximumCapacity()", "func maximumCapacity(_ fixture: Data?)")
    health = re.sub(r'CommandRunner\.run\([^\n)]*\)', "fixture", health)
    return """extension BatteryReader {
    private static func metrics() -> (cycles: Int?, full: Int?, design: Int?, input: Double?, charge: Double?) {
        (4, 5100, 5500, 42, 15)
    }
    static func parseFixture(_ list: [Any]) -> BatteryInfo? {
""" + loop + "\n" + health


def isolate(source):
    store = extract(source, "Store").replace("UserDefaults", "MemoryDefaults")
    percentage = re.search(r"^    static func percentage\(.*?^    \}", extract(source, "BatteryReader"), re.S | re.M)
    if percentage is None:
        raise RuntimeError('Expected BatteryReader.percentage')
    # Advance engine timestamps in the one-shot timeout test without changing run-loop deadlines.
    engine = re.sub(r"(?m)^[ \t]*//[^\n]*", "", extract(source, "Engine")).replace("Date()", "Sim.now")
    # Exercise the real deferred verification path, shortening only its delay in the test binary.
    engine = re.sub(r"(\badapterCheckDelay:\s*TimeInterval\s*=\s*)2(?:\.0+)?\b", r"\g<1>0.06", engine)
    parts = ["import Combine\nimport Foundation", store, extract(source, "BatteryInfo"),
             "enum BatteryReader {", percentage[0], "    static func current() -> BatteryInfo? { Sim.read() }", "}",
             parser_probes(source), FAKES, engine, TESTS]
    isolated = "\n\n".join(parts)
    # Fail closed if a genuine I/O dependency ever moves to a selected declaration.
    deny = (r"\b(?:IOKit|IOPS\w*|IOService\w*|NSApp\w*|NSWorkspace|NSProcessInfo|"
            r"UserDefaults|CFPreferences\w*|Process|NSTask|CommandRunner|"
            r"URL|FileManager|FileHandle|Pipe|posix_spawn\w*|system|popen|exec\w*|kill)\b|"
            r"/opt/homebrew|/usr/|/bin/|/Applications/|/Users/")
    match = re.search(deny, isolated)
    if match:
        raise RuntimeError(f"Unsafe external dependency in test slice: {match[0]}")
    return isolated


FAKES = r'''
final class MemoryDefaults {
    static var values: [String: Any] = ["enabled":false, "upper":80, "lower":20]
    init?(suiteName: String) {}
    func dictionaryRepresentation() -> [String: Any] { Self.values }
    func set(_ value: Any?, forKey key: String) { Self.values[key] = value }
    func integer(forKey key: String) -> Int { Self.values[key] as? Int ?? 0 }
    func bool(forKey key: String) -> Bool { Self.values[key] as? Bool ?? false }
    func object(forKey key: String) -> Any? { Self.values[key] }
}

enum Sim {
    struct State {
        var percent: Int? = 69
        var ac = true
        var charging = false
        var chargeOnEnable = false
        var ineffectiveEnables = 0     // command succeeds, but the power source does not change
        var failedEnables = 0          // command itself fails
        var log = [String]()
        var reads = 0, healthReads = 0
        var idling = false, observing = false
        var installed = true
        var online = true
        var statusOK = true
        var failNext: String?
        var pauseNext: String?
        var blockHealth = false
        var pauseRead = false
        var timedOut = false
        var offset: TimeInterval = 0
    }
    static var now: Date { Date().addingTimeInterval(s.offset) }
    static let gate = DispatchSemaphore(value: 0)
    static let healthGate = DispatchSemaphore(value: 0)
    private static let lock = NSLock()
    private static var state = State()
    static var s: State { withState { $0 } }
    @discardableResult static func withState<T>(_ fn: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return fn(&state)
    }
    static func battery(_ percent: Int?, ac: Bool, charging: Bool = false) {
        withState { $0.percent = percent; $0.ac = ac; $0.charging = charging }
    }
    static func read() -> BatteryInfo? {
        let s = withState { s -> State in
            s.reads += 1
            let captured = s
            s.pauseRead = false
            return captured
        }
        if s.pauseRead { wait(gate) }
        guard let pct = s.percent else { return nil }
        return BatteryInfo(percent: pct, isCharging: s.charging, isAC: s.ac, timeToEmpty: -1,
                           timeToFull: -1, cycleCount: 100, fullCapacity: 4600, designCapacity: 5000,
                           adapterInputWatts: s.ac ? 32 : nil, batteryChargeWatts: s.charging ? 24 : nil)
    }
    static func wait(_ sem: DispatchSemaphore) {
        if sem.wait(timeout: .now()+3) == .timedOut { withState { $0.timedOut = true } }
    }
}
let disable = "adapter disable --for=20m"
let enable = "adapter enable"
let limit = "limit 100"

enum BattControl {
    static var isInstalled: Bool { Sim.s.installed }
    static func run(_ args: [String]) -> String? {
        let cmd = args.joined(separator: " ")
        precondition(!Thread.isMainThread, "batt operation on UI thread")
        let pause = Sim.withState { s -> Bool in
            s.log.append(cmd)
            guard cmd == s.pauseNext else { return false }
            s.pauseNext = nil
            return true
        }
        if pause { Sim.wait(Sim.gate) }
        return Sim.withState { s -> String? in
            // Keep attempted writes in the log even when there is no running service.
            guard s.installed && s.online else { return nil }
            if cmd == s.failNext { s.failNext = nil; return nil }
            switch cmd {
            case "status": return "Power adapter control: " + (s.statusOK ? "✔" : "✘")
            case enable:
                if s.failedEnables > 0 { s.failedEnables -= 1; return nil }
                if s.ineffectiveEnables > 0 { s.ineffectiveEnables -= 1; return "ok" }
                s.ac = true; s.charging = s.chargeOnEnable
            case disable: s.ac = false; s.charging = false
            case limit: break
            default: fatalError("Unexpected simulated command \(cmd)")
            }
            return "ok"
        }
    }
}
enum SystemHealthReader {
    static func maximumCapacity() -> Int? {
        precondition(!Thread.isMainThread, "health check on UI thread")
        if Sim.withState({ $0.healthReads += 1; return $0.blockHealth }) { Sim.wait(Sim.healthGate) }
        return 92
    }
}
final class PowerObserver {
    func start() { Sim.withState { $0.observing = true } }
    func stop() { Sim.withState { $0.observing = false } }
}
final class IdleAssertion {
    func acquire() { Sim.withState { $0.idling = true } }
    func release() { Sim.withState { $0.idling = false } }
}
'''

TESTS = r'''
@MainActor func verify(_ result: Bool, _ title: String, line: Int = #line) {
    if !result {
        let e = Engine.shared
        print("FAIL", line, title, "phase",e.phase, "message",e.message, "info",e.info as Any, "sim", Sim.s)
        exit(1)
    }
}
@MainActor func pump(_ seconds: Double = 0.025) {
    RunLoop.main.run(until: Date(timeIntervalSinceNow:seconds))
}
@MainActor func eventually(_ title: String, timeout: Double = 1.2, line: Int = #line, _ check: () -> Bool) {
    let end = Date(timeIntervalSinceNow: timeout)
    while !check() && end > Date() { pump(0.005) }
    verify(check(),title,line:line)
}
@MainActor func runCase(_ which: String) {
    if which == "bounds" { MemoryDefaults.values = ["upper":-20,"lower":400,"enabled":false] }
    if ["resume", "resumeHigh", "savedNoTool"].contains(which) { MemoryDefaults.values["enabled"] = true }
    if which == "dockHidden" { MemoryDefaults.values["showInDock"] = false }
    let settings = Store.shared
    let e = Engine.shared
    func count(_ cmd: String) -> Int { Sim.s.log.filter { $0 == cmd }.count }
    func verifyReadOnly(_ title: String) {
        verify(Sim.s.log.allSatisfy { $0 == "status" }, title)
        verify(!Sim.s.idling && !settings.enabled && !e.manualDischarge, "inactive control and released idle assertion")
    }
    func startDischarge() {
        settings.enabled = true
        eventually("discharge first") { e.phase == "放电中" && e.info?.isAC == false }
        verify(settings.enabled && Sim.s.idling, "idle assertion acquired")
        verify(Sim.s.log == ["status",limit,disable], "startup command sequence")
    }
    func freshAC(_ percent: Int = 69) {
        Sim.battery(percent, ac:true, charging:true)
        e.setPanelVisible(true)
        eventually("AC sample ready") { e.info?.percent == percent && e.info?.isCharging == true }
    }
    func oneShot() {
        freshAC()
        e.setCharging(false)
        eventually("battery requested with cycling off") {
            e.manualDischarge && count(disable) == 1 && e.info?.isAC == false
        }
        verify(!settings.enabled && Sim.s.log == ["status",disable], "one-shot checks support before cutoff without changing policy")
    }
    func checkRestored() {
        eventually("manual discharge ended and AC restored") {
            !e.manualDischarge && Sim.s.ac && count(enable) == 1 && !Sim.s.idling
        }
        pump()
        verify(!settings.enabled && MemoryDefaults.values["enabled"] as? Bool == false &&
               count(limit) == 0 && count(disable) == 1 && count(enable) == 1, "one-shot restored exactly once, no limit or policy writes")
    }
    switch which {
    case "dockDefault", "dockHidden", "dockRejected", "dockCycle":
        let initial = which != "dockHidden"
        verify(settings.showInDock == initial, "restore Dock preference or default to visible")
        if which == "dockCycle" { startDischarge() }
        let before = Sim.s
        let change = which != "dockRejected"
        var applied = [Bool]()
        let success = settings.setDockVisibility(!initial) { applied.append($0); return change }
        verify(success == change && applied == [!initial], "apply requested policy once")
        let expected = change ? !initial : initial
        verify(settings.showInDock == expected, "changed only if macOS accepted the policy")
        if change {
            verify(MemoryDefaults.values["showInDock"] as? Bool == expected, "setting persisted")
        } else {
            verify(MemoryDefaults.values["showInDock"] == nil, "rejected change not persisted")
        }
        verify(settings.setDockVisibility(expected) { _ in false }, "duplicate does not reapply")
        pump()
        verify(settings.enabled == (which == "dockCycle") && settings.upper == 80 && settings.lower == 20,
               "Dock changes leave automatic cycle and thresholds intact")
        verify(Sim.s.log == before.log && Sim.s.idling == before.idling && Sim.s.ac == before.ac,
               "Dock changes do not send power commands")
    case "percentage":
        for p in 0...100 {
            for factor in [1, 2, 10, 100] {
                verify(BatteryReader.percentage(current:p*factor,maximum:100*factor) == p,"exact percent \(p) factor \(factor)")
            }
        }
        verify(BatteryReader.percentage(current:Int.max-1,maximum:Int.max) == 99,"overflow-safe conversion")
        verify(BatteryReader.percentage(current:1,maximum:3) == 33,"round down")
        verify(BatteryReader.percentage(current:100,maximum:0) == nil,"zero maximum")
        verify(BatteryReader.percentage(current:-1,maximum:100) == nil,"negative reading")
        verify(BatteryReader.percentage(current:101,maximum:100) == 100,"upper cap")
    case "readers":
        let ups: [String:Any] = ["TypeKey":"UPS","CurrentCapacityKey":97,"MaxCapacityKey":100]
        let absent: [String:Any] = ["TypeKey":"InternalBatteryType","IsPresentKey":false,"CurrentCapacityKey":1,"MaxCapacityKey":100]
        var battery: [String:Any] = ["TypeKey":"InternalBatteryType","CurrentCapacityKey":57,"MaxCapacityKey":100,
                                     "PowerSourceStateKey":"ACPowerValue", "IsChargingKey":true]
        verify(BatteryReader.parseFixture([ups,absent]) == nil,"exclude UPS and absent batteries")
        let sample = BatteryReader.parseFixture([ups,absent,battery])
        verify(sample?.percent == 57 && sample?.isAC == true && sample?.isCharging == true,"internal battery wins")
        verify(sample?.adapterInputWatts == 42 && sample?.batteryChargeWatts == 15,"AC telemetry")
        battery["IsChargingKey"] = false
        battery["PowerSourceStateKey"] = "BatteryPowerValue"
        let discharged = BatteryReader.parseFixture([battery])
        verify(discharged?.percent == 57 && discharged?.batteryChargeWatts == nil && discharged?.adapterInputWatts == nil,"battery telemetry")
        func json(_ value: String) -> Data {
            Data(#"{"SPPowerDataType":[{},{"sppower_battery_health_info":{"sppower_battery_health_maximum_capacity":\#(value)}}]}"#.utf8)
        }
        verify(FixtureHealth.maximumCapacity(json(#""98%""#)) == 98, "health string")
        verify(FixtureHealth.maximumCapacity(json("83")) == 83, "health number")
        verify(FixtureHealth.maximumCapacity(json("101")) == nil && FixtureHealth.maximumCapacity(nil) == nil,"invalid health data")
    case "bounds":
        verify((50...100).contains(settings.upper) && (1...50).contains(settings.lower) && settings.lower < settings.upper, "load clamp")
        settings.upper = 90
        settings.lower = 50
        settings.upper = 50
        verify(settings.lower == 49, "adjust dependent bound")
        verify(MemoryDefaults.values["lower"] as? Int == 49, "persist adjusted lower")
    case "monitor":
        e.setPanelVisible(true)
        eventually("initial sample while off") { e.info?.percent == 69 }
        Sim.battery(57,ac:false)
        eventually("continuous sample while off", timeout: 23) { e.info?.percent == 57 }
        verify(e.phase == "已关闭" && !settings.enabled && Sim.s.log.isEmpty, "read-only off mode")
        e.setPanelVisible(false)
        pump()
        verify(!Sim.s.observing, "stop watching when hidden and disabled")
    case "cycle":
        startDischarge()
        settings.lower = 30
        eventually("lower target message") { e.message.contains("30%") }
        verify(count(disable) == 1 && count(enable) == 0,"no spurious commands on edit")
        Sim.battery(31,ac:false); e.tick()
        eventually("above lower") { e.info?.percent == 31 && e.phase == "放电中" }
        settings.lower = 31
        eventually("equal lower -> AC idle") { count(enable) == 1 && e.phase == "已接电源" }
        verify(!e.message.contains("正在充电"),"no charging claim when idle")
        Sim.battery(31,ac:false); e.tick()
        eventually("unplugged") { e.phase == "等待电源" }
        Sim.battery(61,ac:true,charging:true); e.tick()
        eventually("charging") { e.phase == "充电中" }
        settings.upper = 72
        eventually("upper target message") { e.message.contains("72%") }
        Sim.battery(71,ac:true,charging:true); e.tick()
        eventually("below upper") { e.info?.percent == 71 && e.phase == "充电中" }
        verify(count(disable) == 1,"no early cutoff")
        Sim.battery(72,ac:true); e.tick()
        eventually("equal upper") { count(disable) == 2 && e.phase == "放电中" }
        settings.enabled = false
        eventually("restoration complete") { e.phase == "已关闭" && Sim.s.log.suffix(2) == [enable,limit] }
        verify(!Sim.s.idling,"idle assertion released")
    case "low":
        Sim.battery(20,ac:true,charging:true)
        Sim.withState { $0.chargeOnEnable = true }
        settings.enabled = true
        eventually("low battery charges first") { e.phase == "充电中" }
        verify(count(enable) == 1 && count(disable) == 0,"start at or below lower")
    case "health":
        Sim.withState { $0.blockHealth = true }
        e.refreshSystemHealth()
        eventually("health started") { Sim.s.healthReads == 1 }
        e.refreshSystemHealth()
        startDischarge()
        verify(e.systemMaximumCapacity == nil && !Sim.s.timedOut, "health independent of control")
        Sim.healthGate.signal()
        eventually("health result") { e.systemMaximumCapacity == 92 }
        verify(Sim.s.healthReads == 1,"health requests coalesced")
    case "toggle":
        Sim.withState { $0.pauseNext = "status" }
        settings.enabled = true
        eventually("initial start pending") { count("status") == 1 }
        settings.enabled = false
        settings.enabled = true
        Sim.gate.signal()
        eventually("last toggle wins") { e.phase == "放电中" && count("status") >= 2 }
        pump()
        verify(settings.enabled && Sim.s.idling && Sim.s.log.last == disable, "active after rapid restart")
        settings.enabled = false
        eventually("final stop") { e.phase == "已关闭" && Sim.s.log.suffix(2) == [enable,limit] }
        verify(!Sim.s.idling,"no stale assertion")
    case "quit":
        startDischarge()
        Sim.withState { $0.pauseNext = enable }
        var replies = 0
        e.restoreBeforeQuit { verify(Thread.isMainThread,"quit reply on main"); replies += 1 }
        eventually("restore started") { count(enable) == 1 }
        verify(!Sim.s.timedOut && replies == 0, "quit did not wait on control queue")
        Sim.gate.signal()
        eventually("quit reply") { replies == 1 }
        pump()
        verify(!Sim.s.idling && replies == 1 && Sim.s.log.suffix(2) == [enable,limit], "restored before quit")
    case "quitWhenOff":
        var replies = 0
        e.restoreBeforeQuit { replies += 1 }
        eventually("quit when off") { replies == 1 }
        verify(Sim.s.log.isEmpty,"no unnecessary commands on exit")
    case "quitDuringStop":
        startDischarge()
        Sim.withState { $0.pauseNext = enable }
        settings.enabled = false
        eventually("restoration started") { count(enable) == 1 }
        var replies = 0
        e.restoreBeforeQuit { replies += 1 }
        verify(replies == 0 && !Sim.s.timedOut, "quit must not block UI during stop")
        Sim.gate.signal()
        eventually("shutdown waits for existing restore") { replies == 1 }
        pump()
        verify(replies == 1 && count(enable) == 1 && Sim.s.log.suffix(2) == [enable,limit], "exactly one final restore")
    case "stale":
        Sim.withState { $0.pauseRead = true }
        e.setPanelVisible(true)
        eventually("old disabled read is pending") { Sim.s.reads == 1 }
        settings.enabled = true
        settings.lower = 42
        Sim.battery(35,ac:true)
        eventually("new session requested") { count(limit) == 1 }
        pump()
        Sim.gate.signal()
        eventually("latest thresholds and battery used") { e.phase == "已接电源" && e.info?.percent == 35 }
        verify(count(disable) == 0 && count(enable) == 1,"stale read rejected")
    case "startupRefresh":
        Sim.withState { $0.pauseNext = "status"; $0.pauseRead = true }
        settings.enabled = true
        eventually("starting") { count("status") == 1 }
        e.setPanelVisible(true)
        eventually("initial read captured") { Sim.s.reads == 1 }
        Sim.battery(7,ac:true)
        Sim.gate.signal()
        eventually("initial connection done") { count(limit) == 1 }
        pump()
        Sim.gate.signal()
        eventually("uses freshest input after startup") { e.phase == "已接电源" && e.info?.percent == 7 }
        verify(count(disable) == 0 && count(enable) == 1,"no stale decision after startup")
    case "retry":
        startDischarge()
        Sim.battery(nil,ac:false)
        e.tick()
        eventually("transient unavailability") { e.phase == "读取中" && e.info == nil }
        verify(settings.enabled,"allow retry after transient error")
        Sim.battery(67,ac:false)
        e.tick()
        eventually("read recovered") { e.phase == "放电中" && e.info?.percent == 67 }
        Sim.battery(nil,ac:false)
        for _ in 1...2 {
            let reads = Sim.s.reads
            e.tick()
            eventually("retry read") { Sim.s.reads > reads && e.phase == "读取中" }
            pump()
            verify(settings.enabled, "do not count expired failures")
        }
        e.tick()
        eventually("restore when repeated read failures") { !settings.enabled && e.phase == "控制异常" }
        verify(count(enable) == 3 && count(limit) == 2 && count(disable) == 1,
               "missing verification samples exhaust bounded retries and reset the limit once")
    case "limitFailure":
        Sim.withState { $0.failNext = limit }
        settings.enabled = true
        eventually("initial limit error") { !settings.enabled && e.message.contains("上限失败") }
        verify(Sim.s.log == ["status",limit] && !Sim.s.idling, "no adapter write after failed first limit")
    case "installLater":
        Sim.withState { $0.installed = false }
        e.watchStatusItem()
        eventually("service missing") { !e.battInstalled && e.message.contains("未安装") }
        Sim.withState { $0.installed = true }
        e.tick()
        eventually("install recognized") { e.battInstalled && !e.message.contains("未安装") }
        verify(!settings.enabled && Sim.s.log.isEmpty, "installation never starts a cycle")
    case "noTool", "offline", "unsupported", "savedNoTool":
        Sim.withState {
            $0.installed = which != "noTool" && which != "savedNoTool"
            $0.online = which != "offline"
            $0.statusOK = which != "unsupported"
        }
        e.watchStatusItem()
        if which == "savedNoTool" { e.start(resumeCharging:true) }
        else { settings.enabled = true }
        eventually("unavailable controller returns safely to monitoring") {
            !e.switching && e.phase == "已关闭" && !settings.enabled &&
            (e.message.contains("batt") || e.message.contains("不支持"))
        }
        verify(MemoryDefaults.values["enabled"] as? Bool == false, "invalid persisted auto-start cleared")
        Sim.battery(51, ac:false)
        e.tick()
        eventually("monitoring still works without control") { e.info?.percent == 51 && Sim.s.observing }
        verifyReadOnly("failed preflight never changes power or limits")
        if Sim.s.installed { verify(count("status") == 1, "single capability probe") }
        var replies = 0
        e.restoreBeforeQuit { replies += 1 }
        eventually("safe quit after failed preflight") { replies == 1 }
        verifyReadOnly("no deferred restore after unavailable start")
    case "manualNoTool", "manualOffline", "manualUnsupported":
        freshAC()
        Sim.withState {
            $0.installed = which != "manualNoTool"
            $0.online = which != "manualOffline"
            $0.statusOK = which != "manualUnsupported"
        }
        e.setCharging(false)
        eventually("manual discharge preflight finished") { !e.switching }
        pump()
        verifyReadOnly("unavailable controller cannot issue manual discharge")
        verify(Sim.s.ac && e.phase == "已关闭", "blocked cutoff preserves AC and stays off")
        if Sim.s.installed { verify(count("status") == 1, "manual capability probe") }
        if which == "manualNoTool" {
            Sim.battery(60, ac:false)
            e.tick()
            eventually("battery-only sample") { e.info?.isAC == false }
            e.setCharging(true)
            eventually("missing tool blocks manual recovery") { !e.switching }
            verifyReadOnly("no new control request without tool")
        }
    case "cancelStatus", "quitStatus", "quitManualStatus":
        let manual = which == "quitManualStatus"
        let quit = which != "cancelStatus"
        if manual { freshAC() }
        Sim.withState { $0.pauseNext = "status" }
        if manual { e.setCharging(false) } else { settings.enabled = true }
        eventually("capability probe in progress") { count("status") == 1 }
        var replies = 0
        if quit { e.restoreBeforeQuit { replies += 1 } }
        else { settings.enabled = false }
        Sim.gate.signal()
        eventually("preflight cancellation completes") {
            quit ? replies == 1 : (!e.switching && !settings.enabled && e.phase == "已关闭")
        }
        pump(0.15)
        verify(Sim.s.log == ["status"] && !Sim.s.idling && !e.manualDischarge &&
               replies == (quit ? 1 : 0), "cancellation cannot write to hardware before first control request")
    case "cancelTakeover", "quitTakeover":
        // The earlier manual session already cut AC. Its cleanup must survive a cancelled new probe.
        oneShot()
        Sim.withState { $0.pauseNext = "status" }
        settings.enabled = true
        eventually("new probe while old cutoff still active") { count("status") == 2 }
        let quit = which == "quitTakeover"
        var replies = 0
        if quit { e.restoreBeforeQuit { verify(Sim.s.ac, "quit waits for old cutoff cleanup"); replies += 1 } }
        else { settings.enabled = false }
        Sim.gate.signal()
        eventually("prior control is restored on cancellation") {
            Sim.s.ac && (quit ? replies == 1 : (!e.switching && !settings.enabled))
        }
        pump(0.1)
        verify(count(disable) == 1 && count(enable) == 1 && !Sim.s.idling && !e.manualDischarge &&
               replies == (quit ? 1 : 0), "cleanup owned by previous session runs once")
    case "activeServiceLoss", "manualServiceLoss":
        let manual = which == "manualServiceLoss"
        if manual { oneShot() } else { startDischarge() }
        Sim.withState { $0.online = false }
        Sim.battery(settings.lower, ac:false)
        e.tick()
        eventually("loss of service after actual control still reports a failure") {
            !e.switching && e.phase == "控制异常" && !settings.enabled && !e.manualDischarge
        }
        pump(0.15)
        verify(count(enable) == 3 && count(disable) == 1 && !Sim.s.idling && !Sim.s.ac && !e.message.isEmpty,
               "real discharge requires bounded recovery despite unavailable service")
        if manual { verify(count(limit) == 0, "one-shot recovery never writes limits") }
    case "missing", "error", "restoreError":
        if which == "missing" { Sim.battery(nil,ac:false); settings.enabled = true }
        if which == "error" { Sim.withState { $0.failNext = disable }; settings.enabled = true }
        if which == "restoreError" {
            startDischarge()
            Sim.withState { $0.failedEnables = 10 }; settings.enabled = false
        }
        eventually("error reported") { !settings.enabled && e.phase == "控制异常" }
        verify(!Sim.s.idling && !e.message.isEmpty, "error cleanup")
        if which == "missing" { verify(count(disable) == 0,"no cutoff on unavailable input") }
        if which == "restoreError" || which == "missing" {
            verify(count(enable) == 3 && count(limit) == 2, "bounded attempts, single limit reset")
        }
    case "restoreRetry", "restoreThird":
        settings.lower = 3
        settings.upper = 98
        startDischarge()
        let misses = which == "restoreRetry" ? 1 : 2
        Sim.withState { $0.ineffectiveEnables = misses }
        Sim.battery(3, ac:false)
        e.tick()
        eventually("AC detected after ineffective command") { e.phase == "已接电源" && !e.switching }
        pump(0.15)
        verify(e.info?.isAC == true && e.info?.isCharging == false && count(enable) == misses + 1,
               "AC without charging is sufficient and ends the retries")
        verify(settings.enabled && settings.lower == 3 && settings.upper == 98 &&
               count(limit) == 1 && count(disable) == 1, "do not change thresholds or discharge during retry")
    case "restoreDelayed":
        startDischarge()
        Sim.withState { $0.ineffectiveEnables = 1 }
        Sim.battery(settings.lower, ac:false)
        e.tick()
        eventually("first enable issued") { count(enable) == 1 }
        verify(e.phase != "已接电源" && e.phase != "充电中", "no premature success")
        Sim.battery(settings.lower, ac:true, charging:true)
        eventually("delayed AC detected without a notification") { !e.switching && e.phase == "充电中" }
        pump(0.15)
        verify(count(enable) == 1 && settings.enabled, "recheck before resending")
    case "restoreUnplugged":
        startDischarge()
        Sim.withState { $0.ineffectiveEnables = 10 }
        Sim.battery(settings.lower, ac:false)
        e.tick()
        eventually("bounded recovery when unplugged") {
            count(enable) == 3 && !e.switching && e.phase == "等待电源"
        }
        for _ in 0..<6 { e.tick(); pump() }
        verify(settings.enabled && e.info?.isAC == false && count(enable) == 3 &&
               count(disable) == 1 && count(limit) == 1, "no retry storm or false AC indication")
        Sim.battery(settings.lower, ac:true, charging:true)
        e.tick()
        eventually("automatic cycle follows later AC reconnect") { e.phase == "充电中" }
        verify(count(enable) == 3 && settings.enabled, "reconnection needs no new command")
    case "restoreCommandRetry":
        startDischarge()
        Sim.withState { $0.failNext = enable }
        Sim.battery(settings.lower, ac:false)
        e.tick()
        eventually("cycle survives one failed command") { !e.switching && e.phase == "已接电源" }
        verify(settings.enabled && Sim.s.idling && count(enable) == 2 && count(limit) == 1,
               "transient command failure does not stop the cycle")
    case "restoreStopRetry":
        startDischarge()
        Sim.battery(55, ac:true)
        Sim.withState { $0.failNext = enable }
        settings.enabled = false
        eventually("stop recovers from one command error") { !e.switching && e.phase == "已关闭" }
        verify(!settings.enabled && !Sim.s.idling && count(enable) == 2 && count(limit) == 2,
               "AC alone cannot mask a failed enable command")
    case "restoreStopFailure", "restoreManualFailure":
        let automatic = which == "restoreStopFailure"
        if automatic { startDischarge() } else { oneShot() }
        Sim.withState { $0.ineffectiveEnables = 10 }
        if automatic { settings.enabled = false } else { e.setCharging(true) }
        eventually("unverified restore reported") { !e.switching && e.phase == "控制异常" }
        pump(0.15)
        verify(!e.manualDischarge && !settings.enabled && !Sim.s.idling && !Sim.s.ac &&
               count(enable) == 3 && count(limit) == (automatic ? 2 : 0) && count(disable) == 1,
               "failed cleanup is bounded and preserves the limit policy")
        Sim.battery(55, ac:true)
        e.tick()
        eventually("later AC clears only the missing-power warning") { e.phase == "已关闭" && e.info?.isAC == true }
        verify(count(enable) == 3 && !settings.enabled, "late AC recovery does not write commands")
    case "restoreCycleError", "restoreCycleUnreadable":
        startDischarge()
        if which == "restoreCycleError" {
            Sim.withState { $0.failedEnables = 10 }
        } else {
            Sim.withState { $0.pauseNext = enable }
        }
        Sim.battery(settings.lower, ac:false)
        e.tick()
        if which == "restoreCycleUnreadable" {
            eventually("enable pending before loss of telemetry") { count(enable) == 1 }
            Sim.battery(nil, ac:false)
            Sim.gate.signal()
        }
        eventually("persistent control or read failure stops the cycle") {
            !settings.enabled && !e.switching && e.phase == "控制异常"
        }
        Sim.battery(35, ac:true)
        e.tick()
        eventually("power restored outside the app") { e.info?.isAC == true }
        verify(!Sim.s.idling && count(enable) == 3 && count(limit) == 2 &&
               count(disable) == 1 && e.phase == "控制异常", "no recursive retries or hidden service errors")
    case "restoreCycleQuit", "restoreCycleStop":
        startDischarge()
        Sim.withState { $0.ineffectiveEnables = 1 }
        Sim.battery(settings.lower, ac:false)
        e.tick()
        eventually("cycle recovery began") { count(enable) == 1 }
        var replies = 0
        if which == "restoreCycleQuit" {
            e.restoreBeforeQuit { verify(Sim.s.ac, "quit after verified AC"); replies += 1 }
            eventually("cycle recovery joined by quit") { replies == 1 }
        } else {
            settings.enabled = false
            eventually("cycle recovery joined by stop") { !e.switching && e.phase == "已关闭" }
        }
        pump(0.15)
        verify(Sim.s.ac && !Sim.s.idling && count(enable) == 2 && count(limit) == 2 &&
               count(disable) == 1 && replies <= 1, "no duplicate recovery when leaving an active cycle")
    case "restoreManualRetry":
        oneShot()
        e.setPanelVisible(false)
        Sim.withState { $0.ineffectiveEnables = 1 }
        Sim.battery(settings.lower, ac:false)
        e.tick()
        eventually("hidden one-shot verified after retry") {
            Sim.s.ac && !e.switching && !e.manualDischarge && e.phase == "已关闭"
        }
        verify(!settings.enabled && count(enable) == 2 && count(limit) == 0, "manual recovery leaves policy alone")
    case "restoreRestart":
        startDischarge()
        Sim.withState { $0.ineffectiveEnables = 1 }
        settings.enabled = false
        eventually("stop began without AC") { count(enable) == 1 }
        settings.enabled = true
        eventually("new cycle active") { !e.switching && count(disable) == 2 && e.phase == "放电中" }
        pump(0.3)
        verify(count(enable) == 1 && !Sim.s.ac && Sim.s.log.last == disable &&
               settings.enabled && e.phase == "放电中", "cancelled delayed restore cannot affect new cycle")
    case "restoreQuitRetry":
        startDischarge()
        Sim.withState { $0.ineffectiveEnables = 1 }
        settings.enabled = false
        eventually("stop started") { count(enable) == 1 }
        var replies = 0
        e.restoreBeforeQuit { verify(Sim.s.ac && Thread.isMainThread, "wait for AC before reply"); replies += 1 }
        eventually("quit waits for existing retry") { replies == 1 }
        pump(0.15)
        verify(count(enable) == 2 && count(limit) == 2 && replies == 1 && !Sim.s.idling,
               "quit and stop share the same recovery")
    case "statusItem":
        Sim.battery(71, ac:true, charging:true)
        e.watchStatusItem()
        eventually("initial menu bar state without any window") {
            e.info?.percent == 71 && e.info?.isCharging == true && Sim.s.observing
        }
        e.setPanelVisible(true)
        e.setPanelVisible(false)
        eventually("hidden status item continues observing") { Sim.s.observing }
        Sim.battery(73, ac:true); e.tick()
        eventually("AC without charging is distinct") { e.info?.isAC == true && e.info?.isCharging == false }
        Sim.battery(72, ac:false); e.tick()
        eventually("battery source reflected") { e.info?.isAC == false && e.info?.isCharging == false }
        Sim.battery(nil, ac:false); e.tick()
        eventually("old charging value is cleared when missing") { e.info == nil }
        Sim.battery(100, ac:true); e.tick()
        eventually("full AC battery has no charging indication") { e.info?.percent == 100 && e.info?.isCharging == false }
        verify(!Sim.s.idling && Sim.s.log.isEmpty && !settings.enabled, "passive observation only")
        var replies = 0
        e.restoreBeforeQuit { replies += 1 }
        eventually("stop passive observer on quit") { replies == 1 && !Sim.s.observing }
        verify(Sim.s.log.isEmpty, "passive observer never writes on exit")
    case "resume", "resumeHigh":
        let high = which == "resumeHigh"
        Sim.battery(high ? settings.upper : 62, ac:true, charging:!high)
        Sim.withState { $0.chargeOnEnable = true }
        e.start(resumeCharging: true)
        if high {
            eventually("upper bound wins over relaunch hint") { count(disable) == 1 && e.info?.isAC == false }
        } else {
            eventually("preserve ongoing charge across relaunch") { e.phase == "充电中" && e.info?.isCharging == true }
            verify(count(disable) == 0 && settings.enabled, "no initial power cut on resumed charge")
            Sim.battery(settings.upper, ac:true); e.tick()
            eventually("resumed cycle respects upper bound") { count(disable) == 1 && e.info?.isAC == false }
        }
        verify(!e.manualDischarge && settings.enabled && Sim.s.idling, "automatic mode after relaunch")
    case "manualCycle":
        startDischarge()
        Sim.withState { $0.chargeOnEnable = true }
        e.setCharging(true)
        eventually("manual charge during cycle") { count(enable) == 1 && e.info?.isCharging == true }
        e.setCharging(true); pump()
        verify(count(enable) == 1, "duplicate charge request ignored")
        Sim.battery(settings.upper, ac:true); e.tick()
        eventually("automatic cutoff at upper after manual charge") { count(disable) == 2 && e.info?.isAC == false }
        Sim.battery(66, ac:false); e.tick()
        eventually("below upper") { e.info?.percent == 66 }
        e.setCharging(true)
        eventually("back to charging") { count(enable) == 2 && e.info?.isCharging == true }
        e.setCharging(false)
        eventually("manual discharge during cycle") { count(disable) == 3 && e.info?.isAC == false }
        e.setCharging(false); pump()
        verify(count(disable) == 3 && !e.manualDischarge && settings.enabled, "automatic discharge not one-shot")
        Sim.battery(settings.lower, ac:false); e.tick()
        eventually("automatic restore at lower after manual discharge") { count(enable) == 3 && e.info?.isCharging == true }
        verify(settings.enabled && Sim.s.idling && settings.lower == 20 && settings.upper == 80, "cycle preserved")
    case "manualBounds":
        freshAC(settings.lower)
        e.setCharging(false)
        eventually("low sample verified") { !e.switching }
        verify(count(disable) == 0 && !e.manualDischarge, "do not cut at lower limit when off")
        Sim.withState { $0.chargeOnEnable = true }
        settings.enabled = true
        eventually("automatic low charge") { e.phase == "充电中" }
        e.setCharging(false); pump()
        verify(count(disable) == 0, "manual override cannot bypass lower limit")
        Sim.battery(settings.upper, ac:true); e.tick()
        eventually("automatic high cutoff") { count(disable) == 1 && e.info?.isAC == false }
        let previous = count(enable)
        e.setCharging(true); pump()
        verify(count(enable) == previous && settings.enabled, "manual override cannot bypass upper limit")
    case "manualAdapter":
        Sim.battery(63, ac:false)
        e.setPanelVisible(true)
        eventually("already on battery") { e.info?.isAC == false }
        e.setCharging(false)
        eventually("unsupported cutoff ignored") { !e.switching }
        verifyReadOnly("no disable when already disconnected")
        e.setCharging(true)
        eventually("explicit AC without cycle") { Sim.s.ac && !e.switching && e.info?.isAC == true }
        e.setCharging(true); pump()
        verify(Sim.s.log.filter { $0 != "status" } == [enable] && !settings.enabled && !e.manualDischarge, "AC restoration only, no limit or duplicate write")
    case "manualTakeover":
        oneShot()
        settings.enabled = true
        eventually("automatic cycle takes ownership") {
            !e.manualDischarge && Sim.s.idling && count(limit) == 1 && !e.switching && e.phase == "放电中"
        }
        Sim.battery(settings.lower, ac:false); e.tick()
        eventually("normal lower limit after takeover") { e.info?.isAC == true && !e.switching }
        verify(settings.enabled && Sim.s.idling && !e.manualDischarge, "no expired one-shot leaves control mode")
    case "manualOff":
        oneShot()
        e.setCharging(false); pump()
        verify(count(disable) == 1, "duplicate request cannot extend one-shot")
        Sim.withState { $0.pauseNext = enable }
        e.setCharging(true)
        eventually("user resumes AC") { count(enable) == 1 }
        e.setCharging(true)
        Sim.gate.signal()
        checkRestored()
        eventually("restored AC does not imply charging") { e.info?.isAC == true && e.info?.isCharging == false }
        verify(e.phase != "充电中", "do not report charging without confirmation")
    case "manualLow", "manualEdit", "manualTimeout":
        oneShot()
        e.setPanelVisible(false)
        verify(Sim.s.observing, "one-shot remains monitored while hidden")
        if which == "manualTimeout" {
            let before = Sim.s.reads
            Sim.withState { $0.offset = 16 * 60 }; e.tick()
            eventually("16 minute checkpoint") { Sim.s.reads > before && !e.switching }
            pump()
            verify(e.manualDischarge && count(disable) == 1 && count(enable) == 0, "no automatic 15-minute extension")
            Sim.withState { $0.offset = 20 * 60 + 1 }; e.tick()
        } else if which == "manualEdit" {
            Sim.battery(41, ac:false); e.tick()
            eventually("updated live reading") { e.info?.percent == 41 }
            settings.lower = 41
        } else {
            Sim.battery(settings.lower, ac:false); e.tick()
        }
        checkRestored()
    case "manualQuit":
        oneShot()
        Sim.withState { $0.pauseNext = enable }
        var replies = 0
        e.restoreBeforeQuit { replies += 1 }
        eventually("off-mode quit starts adapter restoration") { count(enable) == 1 }
        verify(replies == 0, "wait for restoration without blocking UI")
        e.setCharging(false)
        Sim.gate.signal()
        eventually("one quit response") { replies == 1 }
        checkRestored()
        verify(replies == 1 && !Sim.s.observing, "closed observer and single reply")
    case "manualQuitPending":
        freshAC()
        Sim.withState { $0.pauseNext = disable }
        e.setCharging(false)
        eventually("queued cutoff began") { count(disable) == 1 }
        var replies = 0
        e.restoreBeforeQuit { replies += 1 }
        pump()
        verify(replies == 0, "quit cannot leave in-flight cutoff pending")
        Sim.gate.signal()
        eventually("quit after serial restoration") { replies == 1 }
        checkRestored()
        verify(Sim.s.log.last == enable && replies == 1, "stale cutoff cannot win after exit")
    case "manualFailure":
        freshAC()
        Sim.withState { $0.failNext = disable }
        e.setCharging(false)
        eventually("manual failure reported") { count(disable) == 1 && e.phase == "控制异常" }
        verify(!settings.enabled && !e.manualDischarge && !Sim.s.idling && Sim.s.ac && count(limit) == 0, "manual failure safe cleanup")
    case "manualLostRead":
        oneShot()
        Sim.battery(nil, ac:false)
        for _ in 0..<3 {
            if !e.manualDischarge { break }
            let reads = Sim.s.reads
            e.tick()
            eventually("missing reading handled") { Sim.s.reads > reads }
            pump()
        }
        eventually("manual recovery cannot verify missing samples") { !e.switching && e.phase == "控制异常" }
        verify(!settings.enabled && !e.manualDischarge && !Sim.s.idling && Sim.s.ac &&
               count(disable) == 1 && count(enable) == 3 && count(limit) == 0,
               "manual read failure still tries to restore AC without changing the limit")
    case "manualStale":
        freshAC()
        Sim.withState { $0.pauseRead = true }
        let reads = Sim.s.reads
        e.tick()
        eventually("prior high reading in flight") { Sim.s.reads > reads }
        Sim.battery(settings.lower, ac:true, charging:true)
        e.setCharging(false)
        Sim.gate.signal()
        eventually("fresh reading wins before cut") { e.info?.percent == settings.lower }
        pump()
        verify(count(disable) == 0 && !e.manualDischarge && !settings.enabled, "stale high reading cannot allow unsafe discharge")
    case "manualStop":
        startDischarge()
        Sim.withState { $0.pauseNext = enable }
        e.setCharging(true)
        eventually("manual AC switch started") { count(enable) == 1 }
        settings.enabled = false
        Sim.gate.signal()
        eventually("automatic cycle stopped") { e.phase == "已关闭" && Sim.s.ac && !Sim.s.idling }
        verify(!settings.enabled && !e.manualDischarge && Sim.s.log.suffix(2) == [enable,limit], "stale override cannot restart cycle")
    case "duplicate":
        startDischarge()
        pump()
        var changes = 0
        let observer = e.objectWillChange.sink { changes += 1 }
        let reads = Sim.s.reads
        for _ in 0..<10 { e.tick() }
        eventually("new read") { Sim.s.reads > reads }
        pump()
        verify(changes == 0,"identical read generated \(changes) redundant view updates")
        observer.cancel()
    default:
        fatalError("Unknown test case")
    }
    verify(!Sim.s.timedOut,"a simulated background operation blocked the UI")
    print("PASS",which)
}
MainActor.assumeIsolated { runCase(CommandLine.arguments[1]) }
'''


def main():
    default_source = WORK.parent / 'Sources' / 'main.swift' if WORK.name == 'Tests' else WORK / 'main.swift'
    source = Path(sys.argv[1]) if len(sys.argv) > 1 else default_source
    cases = sys.argv[2:] or "percentage bounds monitor cycle low health toggle quit unsupported missing error restoreError duplicate readers quitWhenOff quitDuringStop stale startupRefresh retry".split()
    if not sys.argv[2:]:
        cases.extend("dockDefault dockHidden dockRejected dockCycle".split())
        cases.extend("statusItem resume resumeHigh manualCycle manualBounds manualAdapter manualTakeover manualOff manualLow manualEdit "
                     "manualTimeout manualQuit manualQuitPending manualFailure manualLostRead manualStale manualStop".split())
        cases.extend("installLater limitFailure noTool offline savedNoTool manualNoTool manualOffline manualUnsupported cancelStatus quitStatus "
                     "quitManualStatus cancelTakeover quitTakeover activeServiceLoss manualServiceLoss".split())
        cases.extend("restoreRetry restoreThird restoreDelayed restoreUnplugged restoreCommandRetry restoreStopRetry "
                     "restoreStopFailure restoreManualFailure restoreManualRetry restoreRestart restoreQuitRetry "
                     "restoreCycleError restoreCycleUnreadable restoreCycleQuit restoreCycleStop".split())
    with TemporaryDirectory(prefix='engine-tests-', dir=WORK) as tmp:
        target = Path(tmp) / 'tests'
        harness = Path(tmp) / 'tests.swift'
        harness.write_text(isolate(source.read_text()))
        subprocess.run(['swiftc', '-module-cache-path', str((WORK.parent if WORK.name == 'Tests' else WORK) / 'modcache'), '-target', 'arm64-apple-macosx27.3', '-O', str(harness), '-o', str(target)],check=True)
        def invoke(case):
            result = subprocess.run([str(target),case],capture_output=True,text=True,timeout=28)
            print(f'[{case}]', (result.stdout+result.stderr).strip()[:1500], flush=True)
            return result.returncode == 0
        with ThreadPoolExecutor(max_workers=4) as pool:
            results = list(pool.map(invoke,cases))
        print(f'{sum(results)}/{len(results)} isolated cases passed')
        return int(not all(results))


if __name__ == '__main__':
    sys.exit(main())
