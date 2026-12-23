import SwiftUI
import AppKit
import IOKit
import IOKit.ps

// ============ 设置持久化（用户级域，不动系统文件） ============
@MainActor
final class Store: ObservableObject {
    static let shared = Store()
    private let ud = UserDefaults(suiteName: "BatteryGuardSettings")!

    @Published private(set) var showInDock: Bool

    // macOS 接受切换后再保存。显示设置与供电引擎相互独立。
    func setDockVisibility(_ visible: Bool, apply: (Bool) -> Bool) -> Bool {
        guard visible != showInDock else { return true }
        guard apply(visible) else { return false }
        showInDock = visible
        ud.set(visible, forKey: "showInDock")
        return true
    }

    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            ud.set(enabled, forKey: "enabled")
            if enabled { Engine.shared.start() } else { Engine.shared.stop() }
        }
    }
    @Published var upper: Int {
        didSet {
            let valid = min(100, max(50, upper))
            if valid != upper { upper = valid }
            guard upper != oldValue else { return }
            ud.set(upper, forKey: "upper")
            if lower >= upper { lower = upper - 1 }
            else { Engine.shared.thresholdsChanged() }
        }
    }
    @Published var lower: Int {
        didSet {
            let valid = min(50, upper - 1, max(1, lower))
            if valid != lower { lower = valid }
            guard lower != oldValue else { return }
            ud.set(lower, forKey: "lower")
            Engine.shared.thresholdsChanged()
        }
    }

    private init() {
        let d = ud.dictionaryRepresentation()
        let high = min(100, max(50, d["upper"] as? Int ?? 100))
        showInDock = d["showInDock"] as? Bool ?? true
        enabled = d["enabled"] as? Bool ?? false
        upper = high
        lower = min(50, high - 1, max(1, d["lower"] as? Int ?? 10))
    }
}

// ============ 电池读数 ============
struct BatteryInfo: Equatable, Sendable {
    var percent: Int
    var isCharging: Bool
    var isAC: Bool
    var timeToEmpty: Int   // 分钟, -1 未知
    var timeToFull: Int    // 分钟, -1 未知
    var cycleCount: Int?
    var fullCapacity: Int?
    var designCapacity: Int?
    var adapterInputWatts: Double?
    var batteryChargeWatts: Double?
}

enum BatteryReader {
    private static func metrics() -> (cycles: Int?, full: Int?, design: Int?, input: Double?, charge: Double?) {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return (nil, nil, nil, nil, nil) }
        defer { IOObjectRelease(service) }
        var properties: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = properties?.takeRetainedValue() as? [String: Any]
        else { return (nil, nil, nil, nil, nil) }
        let data = dict["BatteryData"] as? [String: Any]
        let telemetry = dict["PowerTelemetryData"] as? [String: Any]
        let full = data?["AppleRawMaxCapacity"] as? Int
        let design = data?["DesignCapacity"] as? Int
        let input = (telemetry?["SystemPowerIn"] as? Int).map { Double($0) / 1000.0 }
        let charge = (data?["BatteryPower"] as? Int).map { Double($0) / 1000.0 }
        return (dict["CycleCount"] as? Int, full, design, input, charge)
    }

    // 保留整数百分比的向下取整语义，避免浮点误差把 29/100 变为 28%。
    static func percentage(current: Int, maximum: Int) -> Int? {
        guard current >= 0, maximum > 0 else { return nil }
        if current >= maximum { return 100 }
        let product = current.multipliedFullWidth(by: 100)
        return maximum.dividingFullWidth(product).quotient
    }

    static func current() -> BatteryInfo? {
        guard let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snap)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }

        for src in list {
            guard let desc = IOPSGetPowerSourceDescription(snap, src)?.takeUnretainedValue() as? [String: Any],
                  desc[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  desc[kIOPSIsPresentKey] as? Bool != false,
                  let cur = desc[kIOPSCurrentCapacityKey] as? Int,
                  let max = desc[kIOPSMaxCapacityKey] as? Int,
                  let pct = percentage(current: cur, maximum: max)
            else { continue }
            let charging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
            let ac = ((desc[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue)
            let tte = desc[kIOPSTimeToEmptyKey] as? Int ?? -1
            let ttf = desc[kIOPSTimeToFullChargeKey] as? Int ?? -1
            let h = metrics()
            return BatteryInfo(percent: pct, isCharging: charging, isAC: ac,
                               timeToEmpty: tte, timeToFull: ttf,
                               cycleCount: h.cycles,
                               fullCapacity: h.full, designCapacity: h.design,
                               adapterInputWatts: ac ? h.input : nil,
                               batteryChargeWatts: charging ? h.charge.map { Swift.max(0, $0) } : nil)
        }
        return nil
    }
}

// 在主循环接收电源变化，定时器只补充功率读数和控制超时检查。
@MainActor
final class PowerObserver {
    private var source: CFRunLoopSource?

    func start() {
        guard source == nil else { return }
        source = IOPSNotificationCreateRunLoopSource({ _ in
            DispatchQueue.main.async { Engine.shared.tick() }
        }, nil)?.takeRetainedValue()
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
    }

    func stop() {
        if let source { CFRunLoopSourceInvalidate(source) }
        source = nil
    }
}

final class IdleAssertion {
    private var token: NSObjectProtocol?

    func acquire() {
        guard token == nil else { return }
        token = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled,
                                                      reason: "BatteryGuard 自动充放电")
    }

    func release() {
        if let token { ProcessInfo.processInfo.endActivity(token) }
        token = nil
    }
}

// 仅在后台队列运行。直接读取输出，避免填满管道；超时只终止当前子进程。
enum CommandRunner {
    // 只在 finished 发信号后读取 data，超时路径不读取。
    private final class Output: @unchecked Sendable {
        let finished = DispatchSemaphore(value: 0)
        var data: Data?
    }

    static func run(_ path: String, _ arguments: [String], timeout: TimeInterval,
                    mergeErrors: Bool = false) -> Data? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = mergeErrors ? pipe : FileHandle.nullDevice
        do { try task.run() } catch { return nil }

        let output = Output()
        DispatchQueue.global(qos: .userInitiated).async {
            // 成功执行但没有输出的控制指令同样有效。
            do { output.data = try pipe.fileHandleForReading.readToEnd() ?? Data() }
            catch { output.data = nil }
            task.waitUntilExit()
            output.finished.signal()
        }
        // 即使后代进程持有管道，控制队列也只等待有限时间。
        guard output.finished.wait(timeout: .now() + timeout) == .success else {
            if task.isRunning {
                task.terminate()
                if output.finished.wait(timeout: .now() + 1) == .timedOut, task.isRunning {
                    kill(task.processIdentifier, SIGKILL)
                }
            }
            return nil
        }
        return task.terminationStatus == 0 ? output.data : nil
    }
}

enum SystemHealthReader {
    static func maximumCapacity() -> Int? {
        guard let data = CommandRunner.run("/usr/sbin/system_profiler", ["SPPowerDataType", "-json"], timeout: 12),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = json["SPPowerDataType"] as? [[String: Any]]
        else { return nil }
        for row in rows {
            guard let health = row["sppower_battery_health_info"] as? [String: Any],
                  let raw = health["sppower_battery_health_maximum_capacity"],
                  let value = Int(String(describing: raw).filter(\.isNumber)),
                  (0...100).contains(value) else { continue }
            return value
        }
        return nil
    }
}

enum BattControl {
    static let managed = "/Library/PrivilegedHelperTools/com.local.batteryguard.batt"
    static let homebrew = "/opt/homebrew/bin/batt"
    static let standalone = "/usr/local/bin/batt"

    // 客户端和套接字必须属于同一套安装。控制失败时不要切换到另一套服务重试。
    static func command(_ args: [String], managedRegistered: Bool,
                        executable: (String) -> Bool) -> (String, [String])? {
        if managedRegistered && executable(managed + "/batt") {
            return (managed + "/batt", ["--daemon-socket=" + managed + "/run/batt.sock"] + args)
        }
        guard let path = [homebrew, standalone].first(where: executable) else { return nil }
        return (path, args)
    }

    static var isInstalled: Bool { resolve([]) != nil }

    private static func resolve(_ args: [String]) -> (String, [String])? {
        // 首次注册失败会移走 plist。此时仍可补装或使用已有的外部服务。
        let fm = FileManager.default
        let registered = fm.fileExists(atPath: "/Library/LaunchDaemons/com.local.batteryguard.batt.plist")
        return command(args, managedRegistered: registered, executable: fm.isExecutableFile(atPath:))
    }

    static func run(_ arguments: [String]) -> String? {
        guard let (path, args) = resolve(arguments),
              let data = CommandRunner.run(path, args, timeout: 4, mergeErrors: true) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

// ============ 自动充放电引擎 ============
@MainActor
final class Engine: ObservableObject {
    static let shared = Engine()
    @Published private(set) var info: BatteryInfo?
    @Published private(set) var systemMaximumCapacity: Int?
    private static let monitorText = "仅监测电量，供电由系统管理"
    private static let missingText = "未安装 batt，仅监测电量"
    @Published private(set) var battInstalled = BattControl.isInstalled
    @Published private(set) var message = BattControl.isInstalled ? Engine.monitorText : Engine.missingText
    @Published private(set) var phase = "已关闭"

    private enum Mode { case initial, discharge, charge, awaitingAC }
    private static let adapterCheckDelay: TimeInterval = 2
    private static let adapterAttempts = 3
    private let store = Store.shared
    private let observer = PowerObserver()
    private let idle = IdleAssertion()
    private let controlQueue = DispatchQueue(label: "BatteryGuard.batt", qos: .userInitiated)
    private let healthQueue = DispatchQueue(label: "BatteryGuard.health", qos: .utility)
    private let readQueue = DispatchQueue(label: "BatteryGuard.read", qos: .userInitiated)
    private var timer: Timer?
    private var visible = false
    private var healthBusy = false
    private var lastHealthRead: Date?
    private var reading = false
    private var readAgain = false
    private var failures = 0
    private var mode = Mode.initial
    private var lastDisable: Date?
    private var lastError: String?
    // 只读检查不取得供电控制权。有尚未清理的写入时，切换会话也要保留恢复责任。
    private var needsRestore = false
    @Published private var inFlight = false
    @Published private var restoring = false
    @Published private var requested: Mode?
    @Published private(set) var manualDischarge = false
    private var watchMenu = false
    private var resumeCharge = false
    var switching: Bool { inFlight || restoring || requested != nil || quitting }
    private var quitting = false
    private var quitCompletion: (() -> Void)?
    // 每次控制转换都会换一张令牌，旧的异步结果无权改变新状态。
    private var session = Operation()

    private func newSession() -> Operation {
        session.cancel()
        session = Operation()
        return session
    }

    private func show(_ title: String, _ detail: String) {
        if phase != title { phase = title }
        if message != detail { message = detail }
    }

    // 自动循环关闭且窗口隐藏时，菜单栏只保留电源变化通知，不运行轮询定时器。
    func watchStatusItem() {
        guard !watchMenu, !quitting else { return }
        watchMenu = true
        observer.start()
        tick()
    }

    func setPanelVisible(_ visible: Bool) {
        guard !quitting else { return }
        self.visible = visible
        updateMonitoring()
        if visible { tick() }
    }

    private func updateMonitoring() {
        let interval: TimeInterval = visible ? 5 : 20
        let active = !quitting && (visible || store.enabled || manualDischarge)
        if active, timer?.timeInterval == interval { return }
        timer?.invalidate()
        timer = nil
        guard active else {
            if !watchMenu || quitting { observer.stop() }
            return
        }
        observer.start()
        let t = Timer(fire: Date().addingTimeInterval(interval), interval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = interval / 10
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func refreshSystemHealth() {
        guard !quitting, !healthBusy, lastHealthRead.map({ Date().timeIntervalSince($0) >= 300 }) ?? true else { return }
        healthBusy = true
        healthQueue.async {
            let value = SystemHealthReader.maximumCapacity()
            DispatchQueue.main.async {
                self.healthBusy = false
                guard !self.quitting, let value else { return }
                self.lastHealthRead = Date()
                if self.systemMaximumCapacity != value { self.systemMaximumCapacity = value }
            }
        }
    }

    func start(resumeCharging: Bool = false) {
        guard !quitting, store.enabled else { return }
        requested = nil
        manualDischarge = false
        resumeCharge = resumeCharging
        let current = newSession()
        lastError = nil
        lastDisable = nil
        failures = 0
        mode = .initial
        restoring = false
        inFlight = true
        show("正在启动", "正在连接 batt…")
        updateMonitoring()
        checkController(current, automatic: true)
    }

    private func checkController(_ current: Operation, automatic: Bool) {
        controlQueue.async {
            guard !current.isCancelled else { return }
            let installed = BattControl.isInstalled
            let status = installed ? BattControl.run(["status"]) : nil
            DispatchQueue.main.async {
                guard !current.isCancelled else { return }
                if self.battInstalled != installed { self.battInstalled = installed }
                guard status?.contains("Power adapter control: ✔") == true else {
                    let reason = !installed ? Self.missingText : (status == nil
                        ? "无法连接 batt 服务，请检查服务是否已启动"
                        : "当前设备或 batt 不支持适配器控制")
                    self.inFlight = false
                    if self.needsRestore {
                        self.fail(reason)
                    } else {
                        if self.store.enabled { self.store.enabled = false }
                        self.show("已关闭", reason)
                    }
                    return
                }
                if automatic {
                    self.beginCycle(current)
                } else {
                    // 能力检查期间电量或插头状态可能有变化，先重新采样。
                    self.inFlight = false
                    self.requested = .discharge
                    self.tick()
                }
            }
        }
    }

    private func beginCycle(_ current: Operation) {
        idle.acquire()
        controlQueue.async {
            guard !current.isCancelled else { return }
            let ok = BattControl.run(["limit", "100"]) != nil
            DispatchQueue.main.async {
                guard !current.isCancelled else { return }
                self.inFlight = false
                guard ok else {
                    let reason = "设置充电上限失败，请检查 batt 服务"
                    if self.needsRestore { self.fail(reason) }
                    else {
                        self.store.enabled = false
                        self.show("已关闭", reason)
                    }
                    return
                }
                self.needsRestore = true
                self.tick()
            }
        }
    }

    private func cancelProbe() {
        session.cancel()
        session = Operation()
        requested = nil
        inFlight = false
        mode = .initial
        idle.release()
    }

    func stop() {
        guard !quitting else { return }
        updateMonitoring()
        if !needsRestore && !restoring {
            cancelProbe()
            show("已关闭", battInstalled ? Self.monitorText : Self.missingText)
            if visible || watchMenu { tick() }
            return
        }
        show("正在停止", lastError ?? "正在恢复适配器供电…")
        restoreAdapter()
    }

    private func restoreAdapter(resetLimit: Bool = true) {
        requested = nil
        if !store.enabled || quitting {
            manualDischarge = false
            updateMonitoring()
            inFlight = false
            mode = .initial
            idle.release()
        }
        // 停止或退出时如已在恢复供电，沿用当前校验和剩余重试次数。
        guard !restoring else { return }
        restoring = true
        lastDisable = nil
        tryEnableAdapter(newSession(), resetLimit: resetLimit, attempt: 1)
    }

    private func tryEnableAdapter(_ current: Operation, resetLimit: Bool, attempt: Int) {
        let queue = controlQueue
        let delay = Self.adapterCheckDelay
        if attempt > 1 {
            show("切换中", "正在重试恢复外接供电（\(attempt - 1)/\(Self.adapterAttempts - 1)）…")
        }
        queue.async {
            guard !current.isCancelled else { return }
            let sent = BattControl.run(["adapter", "enable"]) != nil
            guard !current.isCancelled else { return }
            // 指令完成后重新读系统电源来源。已接电源但电池暂不充电也是成功。
            let first = BatteryReader.current()
            let confirmed = sent && first?.isAC == true
            // 给系统留出切换时间。延迟后先复读，再决定是否需要再次下发指令。
            queue.asyncAfter(deadline: .now() + (confirmed ? 0 : delay)) {
                guard !current.isCancelled else { return }
                let sample = confirmed ? first : BatteryReader.current()
                DispatchQueue.main.async {
                    guard !current.isCancelled else { return }
                    if self.info != sample { self.info = sample }
                    if (!sent || sample?.isAC != true) && attempt < Self.adapterAttempts {
                        self.tryEnableAdapter(current, resetLimit: resetLimit, attempt: attempt + 1)
                        return
                    }
                    self.finishAdapterCheck(current, resetLimit: resetLimit, sent: sent, sample: sample)
                }
            }
        }
    }

    private func finishAdapterCheck(_ current: Operation, resetLimit: Bool, sent: Bool, sample: BatteryInfo?) {
        if store.enabled && !quitting, sent, let sample {
            // 电源线可能未连接。保持自动循环等待接电，不继续放电，也不无限发送指令。
            mode = sample.isAC ? .charge : .awaitingAC
            restoring = false
            tick()
            return
        }
        if !sent {
            lastError = "恢复供电指令失败，请检查 batt 服务"
        } else if sample == nil {
            lastError = "无法读取电源状态，请检查外接供电"
        }
        // 指令或读数持续失败时沿用原有停止流程。restoring 防止重新发起整组重试。
        if store.enabled && !quitting { store.enabled = false }
        controlQueue.async {
            guard !current.isCancelled else { return }
            let limitOK = !resetLimit || BattControl.run(["limit", "100"]) != nil
            DispatchQueue.main.async {
                guard !current.isCancelled else { return }
                self.restoring = false
                self.needsRestore = false
                if !limitOK && self.lastError == nil {
                    self.lastError = "恢复充电上限失败，请检查 batt 服务"
                }
                if let error = self.lastError {
                    self.show("控制异常", error)
                } else if sample?.isAC != true {
                    // 指令返回成功但尚未读到交流电，稍后接电时可清除此提示。
                    self.mode = .awaitingAC
                    self.show("控制异常", "多次尝试后仍未检测到外接供电，请检查充电器")
                } else {
                    self.show("已关闭", "仅监测电量，供电由系统管理")
                }
                if self.quitting { self.finishQuit() }
                else if self.visible || self.watchMenu { self.tick() }
            }
        }
    }

    func restoreBeforeQuit(completion: @escaping () -> Void) {
        guard !quitting else { return }
        quitting = true
        quitCompletion = completion
        updateMonitoring()
        show("正在退出", "正在结束任务…")
        if needsRestore || restoring {
            restoreAdapter(resetLimit: store.enabled)
        } else {
            cancelProbe()
            DispatchQueue.main.async { self.finishQuit() }
        }
    }

    private func finishQuit() {
        let completion = quitCompletion
        quitCompletion = nil
        completion?()
    }

    private func fail(_ text: String) {
        lastError = text
        if store.enabled { store.enabled = false }
        else if manualDischarge { restoreAdapter(resetLimit: false) }
        else { show("控制异常", text) }
    }

    // 开启自动循环时，只改变当前方向。关闭循环时，断开适配器最多 20 分钟，不续期。
    func setCharging(_ allow: Bool) {
        guard !switching else { return }
        if !store.enabled && !manualDischarge && !BattControl.isInstalled {
            if battInstalled { battInstalled = false }
            show("已关闭", Self.missingText)
            return
        }
        if !store.enabled && allow {
            guard manualDischarge || info?.isAC != true else { return }
            lastError = nil
            show("切换中", "正在恢复适配器供电…")
            restoreAdapter(resetLimit: false)
            return
        }
        let next: Mode = allow ? .charge : .discharge
        guard mode != next, !manualDischarge, !store.enabled || mode != .initial else { return }
        lastError = nil
        if !store.enabled && next == .discharge {
            inFlight = true
            show("切换中", "正在连接 batt…")
            checkController(newSession(), automatic: false)
            return
        }
        requested = next
        // 请求发生前的读数不能用来切断供电，重新读取后再校验上下限。
        tick()
    }

    private func applyRequest(_ next: Mode, to b: BatteryInfo) {
        guard !store.enabled || next != .charge || b.percent < store.upper else {
            evaluate(b)
            return
        }
        if next == .discharge {
            guard b.percent > store.lower, b.isAC else {
                if store.enabled { evaluate(b) }
                else { show("已关闭", b.isAC ? "电量已到下限，保留适配器供电" : "当前已使用电池供电") }
                return
            }
            if !store.enabled {
                manualDischarge = true
                failures = 0
                updateMonitoring()
            }
        }
        switchTo(next)
    }

    private func evaluateManual(_ b: BatteryInfo) {
        let elapsed = lastDisable.map { Date().timeIntervalSince($0) } ?? .infinity
        if b.percent <= store.lower || elapsed >= 20 * 60 || (b.isAC && elapsed >= 60) {
            show("切换中", "正在恢复适配器供电…")
            restoreAdapter(resetLimit: false)
        } else if b.isAC {
            show("切换中", "等待切换到电池供电")
        } else {
            let minutes = max(1, Int(ceil((20 * 60 - elapsed) / 60)))
            show("放电中", "降至 \(store.lower)% 或约 \(minutes) 分钟后恢复供电")
        }
    }

    private func switchTo(_ next: Mode) {
        if next == .charge {
            show("切换中", "正在恢复适配器供电…")
            restoreAdapter()
            return
        }
        guard next == .discharge else { return }
        needsRestore = true
        let current = newSession()
        inFlight = true
        if mode != next { show("切换中", "正在切换到电池供电…") }
        controlQueue.async {
            guard !current.isCancelled else { return }
            let ok = BattControl.run(["adapter", "disable", "--for=20m"]) != nil
            DispatchQueue.main.async {
                guard !current.isCancelled else { return }
                self.inFlight = false
                guard ok else { self.fail("batt 控制失败，请检查服务"); return }
                self.mode = next
                self.lastDisable = Date()
                self.tick()
            }
        }
    }

    func tick() {
        guard !quitting else { return }
        let installed = BattControl.isInstalled
        if battInstalled != installed {
            battInstalled = installed
            if !switching && !store.enabled && !manualDischarge && phase == "已关闭" {
                show("已关闭", installed ? Self.monitorText : Self.missingText)
            }
        }
        if reading { readAgain = true; return }
        reading = true
        let current = session
        readQueue.async {
            let snapshot = BatteryReader.current()
            DispatchQueue.main.async {
                self.reading = false
                guard !self.quitting else { return }
                if self.readAgain {
                    // 采样期间可能刚完成供电切换或启动，旧读数不能再触发指令。
                    self.readAgain = false
                    self.tick()
                    return
                }
                guard !current.isCancelled else { return }
                if self.info != snapshot { self.info = snapshot }
                guard !self.inFlight, !self.restoring else { return }
                if self.mode == .awaitingAC && !self.store.enabled && snapshot?.isAC == true {
                    self.mode = .initial
                    self.show("已关闭", "仅监测电量，供电由系统管理")
                }
                let request = self.requested
                if request != nil { self.requested = nil }
                guard self.store.enabled || self.manualDischarge || request != nil else { return }
                guard let snapshot else {
                    self.failures += 1
                    if self.mode == .initial || self.failures >= 3 {
                        self.fail("无法读取内置电池，已停止循环")
                    } else {
                        self.show("读取中", "暂时无法读取电池，正在重试…")
                    }
                    return
                }
                self.failures = 0
                if let request { self.applyRequest(request, to: snapshot) }
                else if self.manualDischarge { self.evaluateManual(snapshot) }
                else { self.evaluate(snapshot) }
            }
        }
    }

    func thresholdsChanged() {
        guard !quitting, store.enabled || manualDischarge, !inFlight, !restoring else { return }
        if !manualDischarge, let info { updateStatus(info) }
        tick()
    }

    private func evaluate(_ b: BatteryInfo) {
        switch mode {
        case .initial:
            // 应用内更新重启可延续原来的充电方向，普通启动仍按原有规则运行。
            let charge = b.percent <= store.lower || (resumeCharge && b.percent < store.upper)
            resumeCharge = false
            switchTo(charge ? .charge : .discharge)
            return
        case .discharge:
            if b.percent <= store.lower { switchTo(.charge); return }
            let elapsed = lastDisable.map { Date().timeIntervalSince($0) } ?? .infinity
            // 20 分钟自动恢复前续期；唤醒后发现适配器已恢复时提前重新检查。
            if elapsed >= 15 * 60 || (b.isAC && elapsed >= 60) {
                switchTo(.discharge)
                return
            }
        case .charge, .awaitingAC:
            if b.isAC {
                mode = .charge
                if b.percent >= store.upper { switchTo(.discharge); return }
            }
        }
        updateStatus(b)
    }

    private func updateStatus(_ b: BatteryInfo) {
        switch mode {
        case .initial: break
        case .discharge:
            if b.isAC {
                show("切换中", "等待电池供电，目标 \(store.lower)%")
            } else {
                show("放电中", "降至 \(store.lower)% 时恢复充电")
            }
        case .awaitingAC:
            show("等待电源", "多次尝试后仍未检测到外接供电，请检查充电器")
        case .charge:
            if !b.isAC {
                show("等待电源", "连接充电器后充电至 \(store.upper)%")
            } else if b.isCharging {
                show("充电中", "达到 \(store.upper)% 时开始放电")
            } else if b.percent >= 100 {
                show("已充满", "电池已充满")
            } else {
                show("已接电源", "当前未充电，目标 \(store.upper)%")
            }
        }
    }
}

import Foundation
import SQLite3

// MARK: - 系统电池历史（仅在后台读取）
struct PowerPoint: Sendable {
    let date: Date
    let level: Int
    let charging: Bool
    let temperature: Double?
}

struct HourAmount: Sendable {
    let date: Date
    let value: Double
}

struct PowerRecords: Sendable {
    var points: [PowerPoint] = []
    var screen: [HourAmount] = []
    var drain: [HourAmount] = []
}

enum PowerLog {
    // 各系统版本的表和留存时间可能不同。每个查询单独执行，缺表时保留其余数据。
    static func read(from start: Date, to end: Date) -> PowerRecords {
        var records = PowerRecords()
        guard start < end else { return records }
        let path = "/private/var/db/powerlog/Library/BatteryLife/CurrentPowerlog.PLSQL"
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_PRIVATECACHE | SQLITE_OPEN_NOFOLLOW
        let status = sqlite3_open_v2(path, &handle, flags, nil)
        defer { sqlite3_close(handle) }
        guard status == SQLITE_OK, let db = handle, sqlite3_db_readonly(db, "main") == 1 else { return records }

        func query<T>(_ sql: String, since lower: Date,
                      row: (OpaquePointer, Date) -> T?) -> [T] {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
                  let stmt = statement, sqlite3_stmt_readonly(stmt) == 1,
                  sqlite3_bind_double(stmt, 1, lower.timeIntervalSince1970) == SQLITE_OK,
                  sqlite3_bind_double(stmt, 2, end.timeIntervalSince1970) == SQLITE_OK else { return [] }
            var values: [T] = []
            while !Task.isCancelled {
                switch sqlite3_step(stmt) {
                case SQLITE_ROW:
                    guard let timestamp = number(stmt, 0) else { continue }
                    if let item = row(stmt, Date(timeIntervalSince1970: timestamp)) { values.append(item) }
                case SQLITE_DONE: return values
                default: return []
                }
            }
            return []
        }

        func point(_ stmt: OpaquePointer, _ date: Date) -> PowerPoint? {
            guard let level = number(stmt, 1), (0...100).contains(level),
                  let charging = number(stmt, 2), charging == 0 || charging == 1 else { return nil }
            let temperature = number(stmt, 3).flatMap { (-40...100).contains($0) ? $0 : nil }
            return PowerPoint(date: date, level: Int(level.rounded()), charging: charging == 1,
                              temperature: temperature)
        }

        let detailed = query("""
            SELECT timestamp, Level, IsCharging, Temperature FROM PLBatteryAgent_EventBackward_Battery
            WHERE timestamp >= ? AND timestamp < ? ORDER BY timestamp
            """, since: max(start, end.addingTimeInterval(-86400)), row: point)
        let summary = query("""
            SELECT timestamp, Level, IsCharging, NULL FROM PLBatteryAgent_EventBackward_BatteryUI
            WHERE timestamp >= ? AND timestamp < ? ORDER BY timestamp
            """, since: start, row: point)

        // 同一事件在两个表内的时间差通常只有几毫秒。保留详细事件及缺口处的摘要。
        var index = 0
        let gaps = summary.filter { sample in
            while index < detailed.count && sample.date.timeIntervalSince(detailed[index].date) > 1 {
                index += 1
            }
            return index == detailed.count || detailed[index].date.timeIntervalSince(sample.date) > 1
        }
        records.points = (gaps + detailed).sorted { $0.date < $1.date }

        let calendar = Calendar.current
        records.screen = query("""
            SELECT timestamp, ScreenOn FROM PLDisplayAgent_Aggregate_ScreenOn
            WHERE timestamp >= ? AND timestamp < ? AND timeInterval = 3600 ORDER BY timestamp
            """, since: start.addingTimeInterval(-1800)) { stmt, date in
            // 屏幕统计时间常比所属整点早几十秒。以最近整点为桶起点。
            guard let hour = calendar.dateInterval(of: .hour, for: date.addingTimeInterval(1800))?.start,
                  hour >= start, hour < end, let seconds = number(stmt, 1), seconds >= 0 else { return nil }
            return HourAmount(date: hour, value: min(3600, seconds))
        }
        records.drain = query("""
            SELECT timestamp, Level FROM PLBatteryAgent_Aggregate_UILevel
            WHERE timestamp >= ? AND timestamp < ? AND timeInterval = 3600 ORDER BY timestamp
            """, since: start) { stmt, date in
            guard let hour = calendar.dateInterval(of: .hour, for: date)?.start, hour >= start,
                  let level = number(stmt, 1), level >= 0 else { return nil }
            return HourAmount(date: hour, value: level)
        }
        return records
    }

    private static func number(_ stmt: OpaquePointer, _ column: Int32) -> Double? {
        let type = sqlite3_column_type(stmt, column)
        guard type == SQLITE_INTEGER || type == SQLITE_FLOAT else { return nil }
        let value = sqlite3_column_double(stmt, column)
        return value.isFinite ? value : nil
    }
}

// MARK: - 电池历史。日按本地日历划分，小时按实际经过的时间划分。
enum UsageRange: Int, CaseIterable, Sendable {
    case hours, days
    var count: Int { self == .hours ? 24 : 10 }
    func boundaries(now: Date, calendar: Calendar) -> [Date] {
        if self == .hours {
            let hour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
            return (-23...1).map { hour.addingTimeInterval(Double($0) * 3600) }
        }
        let day = calendar.startOfDay(for: now)
        return (-9...1).compactMap { calendar.date(byAdding: .day, value: $0, to: day) }
    }
}

struct ChargeSpan: Sendable, Identifiable {
    var id: Date { start }
    let start: Date
    var end: Date
    let initial: Int
    var final: Int
    var finished: Bool
    var duration: TimeInterval { end.timeIntervalSince(start) }

    static func collect(_ points: [PowerPoint]) -> [ChargeSpan] {
        var spans: [ChargeSpan] = []
        for (a, b) in zip(points, points.dropFirst()) where a.charging {
            let seconds = b.date.timeIntervalSince(a.date)
            // 休眠或缺失的采样不计为持续充电。
            guard seconds > 0, seconds <= 20 * 60 else { continue }
            if let i = spans.indices.last, spans[i].end == a.date, !spans[i].finished {
                spans[i].end = b.date
                spans[i].final = max(spans[i].final, b.level)
                spans[i].finished = !b.charging
            } else {
                spans.append(ChargeSpan(start: a.date, end: b.date, initial: a.level,
                                        final: max(a.level, b.level), finished: !b.charging))
            }
        }
        return spans
    }
}

struct UsageBucket: Sendable {
    let start: Date
    let end: Date
    var low: Int?
    var high: Int?
    var peakTemperature: Double?
    var charging: TimeInterval?
    var screen: TimeInterval?
    var drain: Double?

    var rangeText: String {
        guard let low, let high else { return "—" }
        return low == high ? "\(high)%" : "\(low)–\(high)%"
    }
    var drainText: String { drain.map { "\(Int($0.rounded()))%" } ?? "—" }

    mutating func add(_ p: PowerPoint) {
        low = min(low ?? p.level, p.level)
        high = max(high ?? p.level, p.level)
        if let t = p.temperature { peakTemperature = max(peakTemperature ?? t, t) }
    }
}

struct UsageReport: Sendable {
    let scope: UsageRange
    let buckets: [UsageBucket]
    let total: UsageBucket
    let bars: [Double?]
    let spans: [ChargeSpan]
    let lastCharge: ChargeSpan?
    let now: Date

    init(_ records: PowerRecords, now: Date, scope: UsageRange, calendar: Calendar = .current) {
        self.scope = scope
        self.now = now
        let dates = scope.boundaries(now: now, calendar: calendar)
        let start = dates[0]
        var result = zip(dates, dates.dropFirst()).map { UsageBucket(start: $0, end: $1) }
        var all = UsageBucket(start: start, end: dates[dates.count-1])
        let points = records.points.filter { $0.date <= now }
        let intervals = ChargeSpan.collect(points)
        lastCharge = intervals.last { $0.finished && $0.duration >= 60 && $0.final > $0.initial }
        spans = intervals.filter { $0.end > start && $0.start < now }
        // 同一小时可能留下多次累计快照，只计最终累计值。
        func byHour(_ rows: [HourAmount]) -> [Date: Double] {
            var values: [Date: Double] = [:]
            for row in rows where row.date >= start && row.date < now && row.value.isFinite && row.value >= 0 {
                values[row.date] = max(values[row.date] ?? 0, row.value)
            }
            return values
        }
        let screenHours = byHour(records.screen)
        let drainHours = byHour(records.drain)
        var levels = [Double?](repeating: nil, count: 96)
        for i in result.indices {
            let from = dates[i], to = min(now, dates[i+1])
            let samples = points.filter { $0.date >= from && $0.date < dates[i+1] }
            var sums = [Int](repeating: 0, count: 4)
            var counts = sums
            for p in samples {
                result[i].add(p)
                all.add(p)
                if scope == .hours {
                    let part = min(3, Int(p.date.timeIntervalSince(from) / 900))
                    sums[part] += p.level
                    counts[part] += 1
                }
            }
            if scope == .hours {
                for part in 0..<4 where counts[part] > 0 {
                    levels[i*4+part] = Double(sums[part]) / Double(counts[part])
                }
            }
            var seconds: Double = 0
            for span in spans where span.start < to && span.end > from {
                seconds += max(0, min(to, span.end).timeIntervalSince(max(from, span.start)))
            }
            if seconds > 0 || (samples.count >= 2 && !samples.contains(where: \.charging)) {
                result[i].charging = seconds
                all.charging = (all.charging ?? 0) + seconds
            }
            for (hour, value) in screenHours where hour >= from && hour < to {
                let amount = min(value, max(0, to.timeIntervalSince(hour)), 3600)
                result[i].screen = (result[i].screen ?? 0) + amount
                all.screen = (all.screen ?? 0) + amount
            }
            for (hour, value) in drainHours where hour >= from && hour < to {
                result[i].drain = (result[i].drain ?? 0) + value
                all.drain = (all.drain ?? 0) + value
            }
        }
        buckets = result
        total = all
        bars = scope == .hours ? levels : result.map(\.drain)
    }
}

// 显式选用属性包装器，兼容未打包 SwiftUIMacros 的命令行工具链。
private typealias ViewState<Value> = SwiftUI.State<Value>
// MARK: - 使用记录
private enum HistoryFormat {
    static func duration(_ seconds: TimeInterval?) -> String {
        guard let seconds else { return "—" }
        let minutes = Int((seconds / 60).rounded())
        if minutes == 0 && seconds > 0 { return "<1 分" }
        if minutes < 60 { return "\(minutes) 分" }
        return minutes % 60 == 0 ? "\(minutes/60) 小时" : "\(minutes/60) 时 \(minutes%60) 分"
    }

    static func clock(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    static func day(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "今天" }
        if cal.isDateInYesterday(date) { return "昨天" }
        return "\(cal.component(.month, from: date))月\(cal.component(.day, from: date))日"
    }

    static func minute(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded() * 60)
    }

    static func label(_ bucket: UsageBucket, hours: Bool) -> String {
        let date = day(bucket.start)
        return hours ? "\(date)  \(clock(bucket.start)) – \(clock(bucket.end))" : date
    }
}

private struct RangePicker: NSViewRepresentable {
    @Binding var scope: UsageRange
    @MainActor final class Coordinator: NSObject {
        var value: Binding<UsageRange>
        init(_ value: Binding<UsageRange>) { self.value = value }
        @objc func picked(_ control: NSSegmentedControl) {
            if let next = UsageRange(rawValue: control.selectedSegment) { value.wrappedValue = next }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($scope) }
    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: ["过去 24 小时", "过去 10 天"], trackingMode: .selectOne,
                                         target: context.coordinator, action: #selector(Coordinator.picked(_:)))
        control.controlSize = .large
        control.segmentDistribution = .fillEqually
        control.setAccessibilityLabel("统计范围")
        return control
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: nsView.intrinsicContentSize.height)
    }
    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.value = $scope
        control.selectedSegment = scope.rawValue
    }
}

private struct UsageHistory: View {
    let active: Bool
    @Binding var scope: UsageRange
    @ViewState private var reports: [UsageReport] = []
    @ViewState private var refreshID = 0

    private func load() async {
        guard active else { return }
        while !Task.isCancelled {
            let now = Date()
            let calendar = Calendar.current
            let snapshot = Engine.shared.info
            let newReports = await Task.detached(priority: .utility) {
                let start = UsageRange.days.boundaries(now: now, calendar: calendar)[0]
                var records = PowerLog.read(from: start, to: now)
                // 系统历史可能延迟几分钟，当前一列补上真实的即时读数。
                if let snapshot {
                    records.points.append(PowerPoint(date: now, level: snapshot.percent,
                                                     charging: snapshot.isCharging, temperature: nil))
                }
                return UsageRange.allCases.map { UsageReport(records, now: now, scope: $0, calendar: calendar) }
            }.value
            guard !Task.isCancelled else { return }
            reports = newReports
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                RangePicker(scope: $scope)
                if reports.indices.contains(scope.rawValue) {
                    let report = reports[scope.rawValue]
                    HistoryHeadline(last: report.lastCharge)
                    if report.total.screen == nil && report.total.drain == nil &&
                        report.total.charging == nil && report.bars.compactMap({ $0 }).count <= 1 {
                        ContentUnavailableView("暂时没有历史记录", systemImage: "chart.bar.xaxis",
                            description: Text("没有读到这个时段的系统记录。仍可查看当前电量。"))
                            .frame(minHeight: 230)
                    } else {
                        UsageCharts(report: report).id(report.total.start)
                        ChargeList(report: report)
                    }
                    HStack(spacing: 6) {
                        Text("系统记录可能延迟。充电时长按采样估算，缺失数据留空。")
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button { refreshID &+= 1 } label: {
                            Label("刷新", systemImage: "arrow.clockwise")
                        }.buttonStyle(.borderless).fixedSize()
                    }
                    .font(.caption).foregroundStyle(.secondary)
                } else {
                    ProgressView("正在读取使用记录…").frame(maxWidth: .infinity, minHeight: 260)
                }
            }
            .padding(.horizontal, 22).padding(.top, 14).padding(.bottom, 20)
            .frame(maxWidth: 940).frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: active ? refreshID : -1) { await load() }
    }
}

private struct HistoryHeadline: View {
    let last: ChargeSpan?
    @StateObject private var data = Summary.observe(.shared)
    var body: some View {
        let s = data.value
        HStack(spacing: 12) {
            Text(s.percent.map { "\($0)%" } ?? "—")
                .font(.system(size: 34, weight: .semibold, design: .rounded)).monospacedDigit().fixedSize()
            Label(s.phase, systemImage: s.symbol)
                .foregroundStyle(s.color).font(.headline).fixedSize()
            ViewThatFits(in: .horizontal) {
                ChargingControls(asMenu: true)
                ChargingControls(asMenu: true).labelStyle(.iconOnly)
            }
            Spacer(minLength: 4)
            if let last {
                let date = HistoryFormat.minute(last.end)
                VStack(alignment: .trailing, spacing: 3) {
                    Text("上次充至 \(last.final)%").font(.headline)
                    Text("\(HistoryFormat.day(date))  \(HistoryFormat.clock(date))")
                        .foregroundStyle(.secondary).font(.subheadline).monospacedDigit()
                }.fixedSize()
            }
        }.padding(.horizontal, 2)
    }
}

private struct UsageCharts: View {
    let report: UsageReport
    @ViewState private var hover: Int?
    @ViewState private var pinned: Int?
    @ViewState private var quarter: Int?

    private var hourly: Bool { report.scope == .hours }
    private var selected: Int? { pinned ?? hover }
    private var bucket: UsageBucket { selected.map { report.buckets[$0] } ?? report.total }
    private var sampleLabel: String {
        guard let quarter, hourly, selected == quarter/4, report.bars.indices.contains(quarter) else {
            return "每 15 分钟"
        }
        let time = report.total.start.addingTimeInterval(Double(quarter) * 900)
        let value = report.bars[quarter].map { "\(Int($0.rounded()))%" } ?? "—"
        return "\(HistoryFormat.clock(time)) – \(HistoryFormat.clock(time.addingTimeInterval(900)))   \(value)"
    }
    private var selectionLabel: String {
        if selected != nil { return HistoryFormat.label(bucket, hours: hourly) }
        let start = HistoryFormat.day(report.total.start)
        let end = HistoryFormat.day(report.now)
        if hourly {
            return "\(start) \(HistoryFormat.clock(report.total.start)) – \(end) \(HistoryFormat.clock(report.now))"
        }
        return "\(start) – \(end)"
    }

    @ViewBuilder private func metric(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(name).font(.subheadline).foregroundStyle(.secondary)
            Text(value).font(.system(size: 17, weight: .semibold, design: .rounded))
                .lineLimit(1).minimumScaleFactor(0.7).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func chart(screen: Bool, height: CGFloat) -> some View {
        UsagePlot(report: report, screen: screen, selected: selected, hover: $hover, pinned: $pinned, quarter: $quarter)
            .frame(height: height)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text(selectionLabel).monospacedDigit()
                Spacer(minLength: 4)
                if let value = bucket.peakTemperature, hourly || selected != nil {
                    Text("最高温度  \(value, specifier: "%.1f") °C").monospacedDigit()
                }
                if pinned != nil {
                    Button { pinned = nil; hover = nil; quarter = nil } label: {
                        Label("取消选择", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless).help("取消选择")
                } else if !hourly && selected == nil {
                    Text("按自然日统计")
                }
            }
            .font(.subheadline).foregroundStyle(.secondary).frame(height: 18)
            HStack(spacing: 10) {
                metric("电量范围", bucket.rangeText)
                metric("累计耗电", bucket.drainText)
                    .help("系统按满电容量统计的耗电量。反复充放电时可能超过 100%。")
                metric("充电时长", HistoryFormat.duration(bucket.charging))
                metric("亮屏时间", HistoryFormat.duration(bucket.screen))
            }
            Divider()
            HStack(spacing: 12) {
                Text(hourly ? "电池电量" : "每日耗电量").font(.headline)
                if hourly { Text(sampleLabel).monospacedDigit().foregroundStyle(.secondary) }
                Spacer()
                if hourly {
                    Label("充电", systemImage: "bolt.fill").foregroundStyle(.green)
                    Label("低于 20%", systemImage: "circle.fill").foregroundStyle(.red)
                } else {
                    Text("累计耗电可超过 100%").foregroundStyle(.secondary)
                }
            }.font(.caption)
            chart(screen: false, height: hourly ? 151 : 135)
            HStack {
                Text("亮屏时间").font(.headline)
                Spacer()
                Text(hourly ? "每小时" : "每天").font(.caption).foregroundStyle(.secondary)
            }
            chart(screen: true, height: 107)
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.quaternary, lineWidth: 0.5))
    }
}

// 两张图使用相同的时间轴和选择区间。一次绘制整组柱形，避免生成大量可交互子视图。
private struct UsagePlot: View {
    let report: UsageReport
    let screen: Bool
    let selected: Int?
    @Binding var hover: Int?
    @Binding var pinned: Int?
    @Binding var quarter: Int?
    private var hourly: Bool { report.scope == .hours }
    private var count: Int { report.buckets.count }
    private var rail: Bool { hourly && !screen }
    private var series: [Double?] {
        screen ? report.buckets.map(\.screen) : report.bars
    }
    private var maxY: Double {
        if hourly { return screen ? 3600 : 100 }
        let high = series.compactMap { $0 }.max() ?? 0
        let step: Double = screen ? 7200 : (high > 200 ? 100 : 20)
        return max(step, ceil((screen ? high : high * 1.13) / step) * step)
    }
    private func yLabel(_ value: Double) -> String {
        if !screen { return "\(Int(value))%" }
        return hourly ? "\(Int(value/60))分" : "\(Int(value/3600))时"
    }
    private func xLabel(_ i: Int) -> String {
        let cal = Calendar.current
        let d = report.buckets[i].start
        if hourly { return String(format: "%02d", cal.component(.hour, from: d)) }
        return "\(cal.component(.month, from: d))/\(cal.component(.day, from: d))"
    }

    private func draw(_ context: inout GraphicsContext, size: CGSize) {
        let width = max(1, size.width - 42)
        let top: CGFloat = 7
        let bottom = size.height - (rail ? 39 : 22)
        let height = bottom - top
        let step = width / CGFloat(count)
        let yMax = maxY
        let data = series
        let grid = Color.secondary.opacity(0.25)
        func line(_ start: CGPoint, _ end: CGPoint, dashed: Bool = false) {
            var path = Path()
            path.move(to: start)
            path.addLine(to: end)
            context.stroke(path, with: .color(grid), style: StrokeStyle(lineWidth: 0.6, dash: dashed ? [3,3] : []))
        }
        func label(_ text: String, _ at: CGPoint, _ anchor: UnitPoint) {
            let value = Text(text).font(.system(size: 10.5, weight: .medium)).monospacedDigit()
                .foregroundStyle(.secondary)
            context.draw(value, at: at, anchor: anchor)
        }

        if rail {
            let base = report.total.start
            for span in report.spans {
                let x = max(0, span.start.timeIntervalSince(base)/86400) * width
                let end = min(1, span.end.timeIntervalSince(base)/86400) * width
                let length = end-x
                guard length >= 0.5 else { continue }
                context.fill(Path(CGRect(x:x, y:top, width:length, height:height)), with: .color(.green.opacity(0.13)))
                let y = bottom + 9
                func strip(_ left: CGFloat, _ w: CGFloat) {
                    let frame = CGRect(x:left, y:y-1.5, width:w, height:3)
                    context.fill(Path(roundedRect: frame, cornerRadius: 1.5), with: .color(.green))
                }
                if length > 18 {
                    strip(x, length/2 - 5)
                    strip(x + length/2 + 5, length/2 - 5)
                    let bolt = Text(Image(systemName: "bolt.fill")).font(.system(size: 11)).foregroundStyle(.green)
                    context.draw(bolt, at: CGPoint(x:x+length/2, y:y))
                } else {
                    strip(x, length)
                }
            }
        }
        if let selected {
            let frame = CGRect(x:CGFloat(selected)*step, y:top, width:step, height:height)
            context.fill(Path(roundedRect: frame, cornerRadius: 3), with: .color(.accentColor.opacity(0.12)))
        }
        for i in 0...4 {
            let y = bottom - CGFloat(i)*height/4
            line(CGPoint(x:0, y:y), CGPoint(x:width, y:y))
            if i.isMultiple(of: 2) {
                label(yLabel(yMax * Double(i)/4), CGPoint(x:width+7, y:y), .leading)
            }
        }
        for i in 0..<count {
            let x = step * CGFloat(i)
            if hourly {
                let h = Calendar.current.component(.hour, from: report.buckets[i].start)
                guard h.isMultiple(of: 3) else { continue }
                line(CGPoint(x:x, y:top), CGPoint(x:x, y:bottom), dashed: true)
                label(xLabel(i), CGPoint(x:x+1, y:size.height-7), .leading)
            } else {
                if i > 0 { line(CGPoint(x:x, y:top), CGPoint(x:x, y:bottom), dashed: true) }
                label(xLabel(i), CGPoint(x:x+step/2, y:size.height-7), .center)
            }
        }
        let unit = width/CGFloat(data.count)
        let barWidth = max(1, unit * (rail ? 0.72 : 0.62))
        for (i, sample) in data.enumerated() {
            guard let value = sample else { continue }
            let h = max(1, min(height, height * value / yMax))
            let x = (CGFloat(i)+0.5)*unit - barWidth/2
            let frame = CGRect(x:x, y:bottom-h, width:barWidth, height:h)
            let color: Color = screen ? .blue : (rail && value < 20 ? .red : .green)
            let faded = selected.map { $0 != (rail ? i/4 : i) } ?? false
            context.fill(Path(roundedRect:frame, cornerRadius:min(h/2,barWidth/2,3)),
                         with:.color(color.opacity(faded ? 0.4 : 1)))
            if !hourly && !screen && value > 0 && !faded {
                let text = Text("\(Int(value.rounded()))%").font(.system(size: 10, weight: .medium)).monospacedDigit()
                context.draw(text, at: CGPoint(x:frame.midX, y:max(6, frame.minY-8)))
            }
        }
    }

    private func move(_ delta: Int) {
        quarter = nil
        pinned = min(count-1, max(0, (selected ?? (delta < 0 ? count : -1)) + delta))
    }

    var body: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width-42)
            let bucketAt: (CGFloat) -> Int = { x in min(count-1, max(0, Int(x / width * CGFloat(count)))) }
            let quarterAt: (CGFloat) -> Int? = { x in rail ? min(95, max(0, Int(x / width * 96))) : nil }
            Canvas { context, size in draw(&context, size: size) }
            Color.clear
                .frame(width: width)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let p):
                        guard pinned == nil else { return }
                        let sample = quarterAt(p.x)
                        if quarter != sample { quarter = sample }
                        let index = bucketAt(p.x)
                        if index != hover { hover = index }
                    case .ended:
                        hover = nil
                        if pinned == nil { quarter = nil }
                    }
                }
                .onTapGesture(coordinateSpace: .local) { p in
                    let i = bucketAt(p.x)
                    let sample = quarterAt(p.x)
                    pinned = pinned == i && quarter == sample ? nil : i
                    quarter = sample
                    hover = i
                }
                .focusable()
                .onKeyPress(.leftArrow) { move(-1); return .handled }
                .onKeyPress(.rightArrow) { move(1); return .handled }
                .onKeyPress(.escape) { pinned = nil; hover = nil; quarter = nil; return .handled }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(screen ? "亮屏时间" : (hourly ? "电池电量" : "每日耗电量"))
                .accessibilityValue(accessibleValue)
                .accessibilityAdjustableAction { move($0 == .increment ? 1 : -1) }
                .help("移到柱形上查看详情，点按锁定时段，左右方向键切换")
            if !series.contains(where: { $0 != nil }) {
                Text("暂无记录").font(.subheadline).foregroundStyle(.secondary)
                    .frame(width: width, height: proxy.size.height-20).allowsHitTesting(false)
            }
        }
    }

    private var accessibleValue: String {
        let bucket = selected.map { report.buckets[$0] } ?? report.total
        let when = selected != nil ? HistoryFormat.label(bucket, hours: hourly) : (hourly ? "过去 24 小时" : "过去 10 天")
        let amount = screen ? HistoryFormat.duration(bucket.screen) : (hourly ? bucket.rangeText : bucket.drainText)
        return "\(when)，\(amount)"
    }
}

private struct ChargeList: View {
    let report: UsageReport
    @ViewState private var expanded = false
    var body: some View {
        let records = report.spans.filter { $0.finished && $0.duration >= 60 && $0.final > $0.initial }
        if !records.isEmpty {
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Text("充电记录").font(.headline)
                    Spacer()
                    Text("已结束 \(records.count) 段").foregroundStyle(.secondary).font(.subheadline)
                }
                ForEach(records.reversed().prefix(expanded ? records.count : 3)) { span in
                    Divider()
                    HStack(spacing: 10) {
                        Image(systemName: "bolt.fill").foregroundStyle(.green).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            let a = HistoryFormat.minute(span.start)
                            let b = HistoryFormat.minute(span.end)
                            let end = Calendar.current.isDate(a, inSameDayAs: b) ? "" : HistoryFormat.day(b) + " "
                            Text("\(HistoryFormat.day(a))  \(HistoryFormat.clock(a)) – \(end)\(HistoryFormat.clock(b))")
                        }
                        Spacer(minLength: 2)
                        Text("\(span.initial)% → \(span.final)%")
                        Text(HistoryFormat.duration(span.duration)).foregroundStyle(.secondary)
                            .frame(minWidth: 82, alignment: .trailing)
                    }
                    .font(.subheadline).monospacedDigit()
                    .accessibilityElement(children: .combine)
                }
                if records.count > 3 {
                    Button(expanded ? "收起记录" : "显示全部记录") { expanded.toggle() }
                        .buttonStyle(.link).font(.subheadline)
                }
            }
            .padding(.horizontal, 3)
        }
    }
}

// MARK: - 只订阅当前视图需要的数据
import Combine

private final class ViewValue<Value: Equatable>: ObservableObject {
    @Published private(set) var value: Value
    init<P: Publisher>(_ initial: Value, _ updates: P) where P.Output == Value, P.Failure == Never {
        value = initial
        updates.removeDuplicates().assign(to: &$value)
    }
}

private extension BatteryInfo {
    var powerStatus: String {
        if isCharging { return "充电中" }
        if !isAC { return "放电中" }
        return percent == 100 ? "已充满" : "已接电源，未充电"
    }
}

private struct Summary: Equatable {
    var percent: Int?
    var phase: String
    var message: String

    @MainActor static func observe(_ engine: Engine) -> ViewValue<Summary> {
        let make: (BatteryInfo?, String, String) -> Summary = { battery, phase, message in
            let status = battery.map { $0.isAC && !$0.isCharging && $0.percent < 100 ? "未充电" : $0.powerStatus }
            let actual = phase == "已关闭" ? (status ?? phase) : phase
            return Summary(percent: battery?.percent, phase: actual, message: message)
        }
        let initial = make(engine.info, engine.phase, engine.message)
        let updates = Publishers.CombineLatest3(engine.$info, engine.$phase, engine.$message)
            .map { make($0, $1, $2) }
        return ViewValue(initial, updates)
    }

    var color: Color {
        switch phase {
        case "放电中": return .orange
        case "充电中", "已充满": return .green
        case "控制异常": return .red
        case "正在启动", "切换中", "正在停止", "正在退出": return .accentColor
        default: return .secondary
        }
    }

    var symbol: String {
        switch phase {
        case "充电中": return "bolt.fill"
        case "放电中": return "arrow.down.circle.fill"
        case "已充满": return "checkmark.circle.fill"
        case "控制异常": return "exclamationmark.triangle.fill"
        case "已关闭": return "pause.circle.fill"
        case "等待电源", "已接电源", "未充电": return "powerplug.fill"
        default: return "arrow.triangle.2.circlepath"
        }
    }
}

private struct ChargeBar: View {
    let summary: Summary
    var body: some View {
        ProgressView(value: summary.percent.map(Double.init), total: 100)
            .progressViewStyle(.linear)
            .tint(summary.color)
            .controlSize(.small)
            .accessibilityLabel("电池电量")
            .accessibilityValue(summary.percent.map { "\($0)%" } ?? "正在读取")
    }
}

private struct Overview: View {
    @StateObject private var data = Summary.observe(.shared)

    var body: some View {
        let s = data.value
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 18) {
                Text(s.percent.map { "\($0)%" } ?? "—")
                    .font(.system(size: 36, weight: .semibold, design: .rounded))
                    .monospacedDigit().fixedSize()
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Image(systemName: s.symbol).foregroundStyle(s.color).accessibilityHidden(true)
                        Text(s.phase).font(.headline)
                    }
                    Text(s.message).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            ChargeBar(summary: s)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - 连续拖动，只有结束编辑时才写入整数阈值
private final class SliderDraft: ObservableObject {
    @Published private(set) var value: Double?
    var dragging = false
    func update(_ newValue: Double?) {
        if newValue != value { value = newValue }
    }
}

private struct ThresholdSlider: View {
    let title: String
    let symbol: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    let color: Color
    @StateObject private var draft = SliderDraft()

    private var bounds: ClosedRange<Double> { Double(range.lowerBound)...Double(range.upperBound) }
    private var displayed: Double {
        min(bounds.upperBound, max(bounds.lowerBound, draft.value ?? Double(value)))
    }

    private func commit(_ raw: Double) {
        let target = min(range.upperBound, max(range.lowerBound, Int(raw.rounded())))
        if value != target { value = target }
    }

    private func setPosition(_ newValue: Double) {
        // 辅助功能及键盘操作可能不会发出结束拖动的回调。
        let event = NSApp.currentEvent?.type
        if draft.dragging || event == .leftMouseDown || event == .leftMouseDragged {
            draft.update(newValue)
        } else {
            commit(newValue)
        }
    }

    private func editingChanged(_ editing: Bool) {
        draft.dragging = editing
        if !editing, let final = draft.value {
            commit(final)
            draft.update(nil)
        }
    }

    private func adjust(_ delta: Int) {
        guard !draft.dragging else { return }
        commit(Double(value + delta))
    }

    var body: some View {
        let number = Int(displayed.rounded())
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
                Text(title)
            }
            .fixedSize().frame(minWidth: 88, alignment: .leading)
            Slider(value: Binding(get: { displayed }, set: setPosition),
                   in: bounds, onEditingChanged: editingChanged) { Text(title) }
                .labelsHidden()
                .tint(color)
                .accessibilityLabel(title)
                .accessibilityValue("\(number)%")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: adjust(1)
                    case .decrement: adjust(-1)
                    @unknown default: break
                    }
                }
                .focusable(true, interactions: .edit)
                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { key in
                    adjust(key.key == .rightArrow || key.key == .upArrow ? 1 : -1)
                    return .handled
                }
                .onDisappear { draft.dragging = false; draft.update(nil) }
            Text("\(number)%")
                .monospacedDigit().fontWeight(.medium)
                .frame(minWidth: 44, alignment: .trailing)
            Stepper(title, value: Binding(get: { value }, set: { commit(Double($0)) }), in: range)
                .labelsHidden().controlSize(.small)
                .accessibilityValue("\(value)%")
                .help("每次调整 1%")
        }
        .padding(.vertical, 3)
    }
}

// 大窗口的两个入口共用同一份可用性判断和控制请求。
private struct ChargingControls: View {
    @ObservedObject private var engine = Engine.shared
    @ObservedObject private var store = Store.shared
    var asMenu = false

    private var canCharge: Bool {
        if engine.switching { return false }
        if engine.manualDischarge { return true }
        guard engine.battInstalled else { return false }
        guard let b = engine.info, !b.isAC, !b.isCharging else { return false }
        return !store.enabled || (b.percent < store.upper && engine.phase != "等待电源")
    }

    private var canStop: Bool {
        guard engine.battInstalled, let b = engine.info, !engine.switching, !engine.manualDischarge else { return false }
        return b.isAC && b.percent > store.lower && engine.phase != "切换中"
    }

    private var detail: String {
        if engine.switching { return "正在切换供电…" }
        if !engine.battInstalled { return "请先安装供电组件。" }
        if engine.phase == "已关闭" && engine.message.contains("batt") { return engine.message }
        guard let b = engine.info else { return "等待电池读数" }
        if b.percent <= store.lower { return "电量已到下限，暂不放电。" }
        if engine.phase == "等待电源" { return "请连接电源适配器。" }
        if !store.enabled { return "停充后使用电池，最多 20 分钟或至 \(store.lower)%。" }
        if b.percent >= store.upper { return "电量已到上限，暂不充电。" }
        return "到达上下限后自动切换。"
    }

    @ViewBuilder private var actions: some View {
        Button { engine.setCharging(true) } label: {
            Label("允许充电", systemImage: "bolt.fill")
        }
        .disabled(!canCharge)
        .help("恢复适配器供电，实际充电状态由 macOS 决定")
        Button { engine.setCharging(false) } label: {
            Label("停止充电", systemImage: "battery.50percent")
        }
        .disabled(!canStop)
        .help(store.enabled ? "切换到电池供电，降至 \(store.lower)% 时恢复" : "切换到电池供电，最多 20 分钟，降至 \(store.lower)% 提前恢复")
    }

    var body: some View {
        if asMenu {
            Menu {
                actions
                Divider()
                Text(detail)
            } label: {
                Label("充电控制", systemImage: "powerplug")
            }
            .fixedSize()
            .help("手动选择当前供电方式")
        } else {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("手动控制")
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                HStack(spacing: 7) { actions }
                    .buttonStyle(.bordered).fixedSize()
            }
            .padding(.vertical, 3)
        }
    }
}

// 通过系统安装器申请权限。BatteryGuard 本身不保存密码，也不使用管理员权限运行。
private struct InstallBattButton: View {
    var body: some View {
        if let installer = Bundle.main.url(forResource: "BatteryGuard-batt", withExtension: "pkg") {
            Button("安装供电组件…") {
                if !NSWorkspace.shared.open(installer) {
                    let alert = NSAlert()
                    alert.messageText = "无法打开安装器"
                    alert.informativeText = "请重新运行 BatteryGuard 完整安装包，勾选供电组件。"
                    alert.runModal()
                }
            }
            .help("打开离线安装包，需要管理员授权。安装后自动循环仍然关闭。")
        } else {
            Text("请用完整安装包添加供电组件").font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct PolicyControls: View {
    @ObservedObject private var engine = Engine.shared
    @ObservedObject var store: Store
    var body: some View {
        if !engine.battInstalled && !store.enabled {
            LabeledContent("供电控制") { InstallBattButton() }
        }
        Toggle(isOn: $store.enabled) {
            Text("自动循环")
            Text("启动后先放电至下限，再充电至上限。")
        }
        .toggleStyle(.switch)
        .disabled(!engine.battInstalled && !store.enabled)
        ThresholdSlider(title: "开始放电", symbol: "arrow.down.circle.fill", value: $store.upper,
                        range: 50...100, color: .orange)
        ThresholdSlider(title: "恢复充电", symbol: "arrow.up.circle.fill", value: $store.lower,
                        range: 1...min(50, store.upper - 1), color: .green)
    }
}

// MARK: - 供电与电池详情
private struct Metric: View {
    let name: String
    let text: String
    init(_ name: String, _ text: String) { self.name = name; self.text = text }
    var body: some View {
        HStack(spacing: 6) {
            Text(name).foregroundStyle(.secondary)
            Spacer(minLength: 2)
            Text(text).monospacedDigit().multilineTextAlignment(.trailing)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

private struct PowerReadings: Equatable {
    var source: String
    var state: String
    var input: String
    var charge: String
    var timeTitle: String
    var time: String

    init(_ b: BatteryInfo?) {
        func watts(_ value: Double?) -> String {
            guard let value, value.isFinite, value >= 0 else { return "—" }
            return String(format: "%.1f W", value)
        }
        source = b.map { $0.isAC ? "适配器" : "电池" } ?? "—"
        state = b.map { $0.isCharging ? "充电中" : ($0.isAC && $0.percent == 100 ? "已充满" : "未充电") } ?? "—"
        input = watts(b?.adapterInputWatts)
        charge = watts(b?.batteryChargeWatts)
        timeTitle = b?.isAC == true ? "预计充满" : "预计可用"
        let minutes = b.map { $0.isAC ? ($0.isCharging ? $0.timeToFull : -1) : $0.timeToEmpty } ?? -1
        if minutes <= 0 { time = "—" }
        else if minutes < 60 { time = "\(minutes) 分钟" }
        else { time = "\(minutes / 60) 小时 \(minutes % 60) 分" }
    }
}

private struct HealthReadings: Equatable {
    let cycles: Int?
    let full: Int?
    let design: Int?
    let maximum: Int?
    init(_ b: BatteryInfo?, _ capacity: Int?) {
        cycles = b?.cycleCount
        full = b?.fullCapacity
        design = b?.designCapacity
        maximum = capacity
    }
}

private struct PowerDetails: View {
    @StateObject private var data = ViewValue(PowerReadings(Engine.shared.info),
                                              Engine.shared.$info.map(PowerReadings.init))
    var body: some View {
        let p = data.value
        HStack(spacing: 24) {
            Metric("供电来源", p.source)
            Metric("充电状态", p.state)
        }
        HStack(spacing: 24) {
            Metric("适配器输入", p.input)
            Metric("电池接收", p.charge)
        }
        Metric(p.timeTitle, p.time)
    }
}

private struct HealthDetails: View {
    @StateObject private var data = ViewValue(
        HealthReadings(Engine.shared.info, Engine.shared.systemMaximumCapacity),
        Engine.shared.$info.combineLatest(Engine.shared.$systemMaximumCapacity).map(HealthReadings.init))
    var body: some View {
        let h = data.value
        HStack(spacing: 24) {
            Metric("最大容量", h.maximum.map { "\($0)%" } ?? "—")
            Metric("循环次数", h.cycles.map { "\($0) 次" } ?? "—")
        }
        Metric("满充 / 设计容量", capacity(h))
    }

    private func capacity(_ h: HealthReadings) -> String {
        guard let full = h.full, let design = h.design else { return "—" }
        return "\(full) / \(design) mAh"
    }
}

@MainActor final class DetailPages: ObservableObject {
    @Published var index = 0
    @Published var visible = false
    @Published var range = UsageRange.hours
}

struct ContentView: View {
    @ObservedObject var pages: DetailPages

    var body: some View {
        Group {
            if pages.index == 0 {
                UsageHistory(active: pages.visible, scope: $pages.range)
            } else {
                ControlDetails()
            }
        }
        .frame(minWidth: 460, minHeight: 360)
    }
}

private struct DockVisibilityToggle: View {
    @ObservedObject private var store = Store.shared

    static func apply(_ visible: Bool) -> Bool {
        let policy: NSApplication.ActivationPolicy = visible ? .regular : .accessory
        return NSApp.activationPolicy() == policy || NSApp.setActivationPolicy(policy)
    }

    private func changeVisibility(_ visible: Bool) {
        let detail = NSApp.keyWindow
        guard store.setDockVisibility(visible, apply: Self.apply) else {
            let alert = NSAlert()
            alert.messageText = "暂时无法更改 Dock 显示设置"
            alert.informativeText = "已保留原来的设置，请稍后重试。"
            alert.runModal()
            return
        }
        // 切换应用类型可能让详情窗口失去焦点，仅恢复仍然打开的窗口。
        DispatchQueue.main.async { [weak detail] in
            guard let detail, detail.isVisible, !detail.isMiniaturized, !NSApp.isHidden else { return }
            NSApp.activate()
            detail.makeKeyAndOrderFront(nil)
        }
    }

    var body: some View {
        Toggle(isOn: Binding(get: { store.showInDock }, set: changeVisibility)) {
            Text("在 Dock 中显示")
            Text("关闭后，仍可从菜单栏打开 BatteryGuard。")
        }
        .toggleStyle(.switch)
    }
}

private struct ControlDetails: View {
    var body: some View {
        Form {
            Section {
                Overview()
                ChargingControls()
            }
            Section("控制策略") { PolicyControls(store: .shared) }
            Section("显示") { DockVisibilityToggle() }
            Section("实时供电") { PowerDetails() }
            Section {
                HealthDetails()
            } header: { Text("电池健康") }
              footer: {
                Text("供电控制由 batt 提供。请保持充电器连接，合盖可能暂停循环。功率读数可能延迟。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
              }
        }
        .formStyle(.grouped)
        .frame(minWidth: 460, minHeight: 360)
    }
}

// MARK: - 菜单栏面板
private struct CompactStatus: View {
    @StateObject private var data = Summary.observe(.shared)
    var body: some View {
        let s = data.value
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().interpolation(.high).frame(width: 32, height: 32)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("BatteryGuard").font(.headline)
                    HStack(spacing: 4) {
                        Image(systemName: s.symbol).foregroundStyle(s.color).accessibilityHidden(true)
                        Text(s.phase).foregroundStyle(.secondary)
                    }.font(.caption)
                }
                Spacer()
                Text(s.percent.map { "\($0)%" } ?? "—")
                    .font(.system(size: 25, weight: .semibold, design: .rounded))
                    .monospacedDigit()
            }
            ChargeBar(summary: s)
            Text(s.message)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct CompactSwitch: View {
    @ObservedObject private var engine = Engine.shared
    @ObservedObject var store: Store
    var body: some View {
        if !engine.battInstalled && !store.enabled {
            InstallBattButton().controlSize(.small)
        } else {
            Toggle(isOn: $store.enabled) {
                HStack(spacing: 6) {
                    Text("自动循环")
                    Text("\(store.lower)% – \(store.upper)%").monospacedDigit()
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .font(.subheadline)
            }
            .toggleStyle(.switch).controlSize(.small)
        }
    }
}

struct CompactView: View {
    let openDetails: () -> Void
    let openAppearance: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            CompactStatus()
            CompactSwitch(store: .shared)
            Divider()
            HStack {
                Button("退出") { NSApp.terminate(nil) }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                Spacer()
                Button(action: openAppearance) {
                    Label("系统外观设置", systemImage: "circle.lefthalf.filled")
                        .labelStyle(.iconOnly)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("在系统设置的“外观”中调整 Liquid Glass")
                Button("详情", action: openDetails)
                    .buttonStyle(.glassProminent).controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 264)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - 菜单栏下方的无箭头玻璃面板
@MainActor final class CompactPanel: NSPanel {
    private let glass = NSGlassEffectView()
    private let radius: CGFloat = 16
    private var placement: (anchor: NSRect, screen: NSRect)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(root: CompactView) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        // 仅保留玻璃本身的圆角边缘，避免额外的矩形窗口阴影。
        hasShadow = false
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        hidesOnDeactivate = false
        isMovable = false
        // 作为独立浮层加入当前应用的全屏空间，不激活详情窗口所在的桌面。
        isFloatingPanel = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary,
                              .transient, .ignoresCycle]
        animationBehavior = .none
        title = "BatteryGuard"
        glass.style = .regular
        glass.cornerRadius = radius
        let host = NSHostingView(rootView: root.onGeometryChange(for: CGSize.self) { $0.size } action: { [weak self] size in
            // 任务消息换行时保持上边沿固定。
            DispatchQueue.main.async {
                guard let self, self.isVisible else { return }
                self.place(size: size)
            }
        })
        host.sizingOptions = [.intrinsicContentSize]
        let size = host.fittingSize
        setContentSize(size)
        // 玻璃的圆角只影响材质。将玻璃及其背后的合成层一起裁到透明容器的轮廓内。
        let shell = NSView(frame: NSRect(origin: .zero, size: size))
        shell.wantsLayer = true
        shell.clipsToBounds = true
        shell.layer?.isOpaque = false
        shell.layer?.backgroundColor = NSColor.clear.cgColor
        shell.layer?.cornerCurve = .continuous
        shell.layer?.cornerRadius = radius
        shell.layer?.masksToBounds = true
        contentView = shell
        glass.frame = shell.bounds
        glass.autoresizingMask = [.width, .height]
        glass.contentView = host
        shell.addSubview(glass)
    }

    static func panelFrame(size: NSSize, anchor: NSRect, screen: NSRect) -> NSRect {
        let width = ceil(size.width), height = ceil(size.height)
        let inset: CGFloat = 6
        let x = min(max(round(anchor.midX - width / 2), screen.minX + inset),
                    screen.maxX - width - inset)
        let y = max(screen.minY + inset, floor(anchor.minY) - 3 - height)
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func place(size: NSSize) {
        guard let placement, size.width > 0, size.height > 0 else { return }
        let next = Self.panelFrame(size: size, anchor: placement.anchor, screen: placement.screen)
        if frame != next { setFrame(next, display: isVisible) }
    }

    func present(below button: NSView) {
        guard let host = glass.contentView else { return }
        let mouse = NSEvent.mouseLocation
        let pointerScreen = NSScreen.screens.first { $0.frame.contains(mouse) }
        let bar = button.window
        let buttonRect = bar?.convertToScreen(button.convert(button.bounds, to: nil))
        // 全屏菜单栏滑出时，按钮所属窗口可能仍在屏幕之外或上一个显示器。
        let byMouse = NSApp.currentEvent?.type == .leftMouseDown || NSApp.currentEvent?.type == .leftMouseUp
        guard let screen = (byMouse ? pointerScreen : nil) ?? bar?.screen ?? pointerScreen ?? NSScreen.main else { return }
        let bounds = screen.frame
        let menuBottom = bounds.maxY - max(screen.safeAreaInsets.top, NSStatusBar.system.thickness)
        var rect = buttonRect ?? .zero
        if rect.isEmpty || !bounds.intersects(rect) || rect.maxY < menuBottom - 64 {
            let x = bounds.contains(mouse) ? mouse.x : bounds.maxX - 24
            rect = NSRect(x: x, y: menuBottom, width: 0, height: 0)
        }
        rect.origin.y = min(rect.minY, menuBottom)
        // 锁定本次弹出的位置，避免菜单栏收回时面板跟着移出屏幕。
        placement = (rect, bounds)
        host.layoutSubtreeIfNeeded()
        place(size: host.fittingSize)
        makeKeyAndOrderFront(nil)
    }
}

// MARK: - 菜单栏只反映实际电量和充电信号，不根据自动循环开关推断。
private struct BatteryIcon: Equatable {
    let symbol: String
    let description: String

    init(_ info: BatteryInfo?) {
        guard let info else {
            symbol = "battery.0percent"
            description = "BatteryGuard · 暂无电池读数"
            return
        }
        let fill: Int
        switch info.percent {
        case ..<10: fill = 0
        case ..<38: fill = 25
        case ..<63: fill = 50
        case ..<88: fill = 75
        default: fill = 100
        }
        symbol = info.isCharging ? "battery.100percent.bolt" : "battery.\(fill)percent"
        description = "BatteryGuard · \(info.percent)% · \(info.powerStatus)"
    }

    @MainActor func image() -> NSImage? {
        let names = [symbol, symbol.replacingOccurrences(of: "percent", with: ""),
                     symbol.hasSuffix(".bolt") ? "bolt.fill" : "battery.50"]
        for name in names {
            if let image = NSImage(systemSymbolName: name, accessibilityDescription: description) {
                image.isTemplate = true
                return image
            }
        }
        return nil
    }
}

// MARK: - 窗口、菜单栏和退出流程
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSToolbarDelegate {
    private var statusItem: NSStatusItem!
    private var statusObservation: AnyCancellable?
    private var panel: CompactPanel!
    private var window: NSWindow?
    private let pageItem = NSToolbarItem.Identifier("BatteryGuard.Pages")
    private let pages = DetailPages()
    private let panelItem = NSToolbarItem.Identifier("BatteryGuard.Panel")
    private var terminating = false
    private var ownsController = false
    private var localClickMonitor: Any?
    private var outsideClickMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 直接运行另一个副本时也不能让两个引擎同时控制同一个适配器。
        let current = NSRunningApplication.current
        if let existing = NSWorkspace.shared.runningApplications.first(where: {
            $0.processIdentifier != current.processIdentifier && !$0.isTerminated &&
            ["com.local.batteryguard", "com.codex.batteryguard"].contains($0.bundleIdentifier ?? "")
        }) {
            existing.activate(options: [])
            NSApp.terminate(nil)
            return
        }
        ownsController = true
        installMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            statusObservation = Engine.shared.$info.map(BatteryIcon.init).removeDuplicates()
                .sink { [weak button] icon in
                    button?.image = icon.image()
                    button?.toolTip = icon.description
                    button?.setAccessibilityLabel(icon.description)
                }
            button.sendAction(on: .leftMouseDown)
            button.action = #selector(toggleCompact)
            button.target = self
        }

        panel = CompactPanel(root: CompactView(
            openDetails: { [weak self] in self?.showWindow() },
            openAppearance: { [weak self] in self?.openAppearance() }))

        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(spaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        if Store.shared.enabled {
            Engine.shared.start(resumeCharging: CommandLine.arguments.contains("--resume-charging"))
        }
        Engine.shared.watchStatusItem()
    }

    private func installMenu() {
        let menu = NSMenu()
        let appItem = menu.addItem(withTitle: "BatteryGuard", action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: "BatteryGuard")
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "关于 BatteryGuard", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(withTitle: "系统外观设置…", action: #selector(openAppearance), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 BatteryGuard", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出 BatteryGuard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let item = menu.addItem(withTitle: "窗口", action: nil, keyEquivalent: "")
        let windows = NSMenu(title: "窗口")
        item.submenu = windows
        windows.addItem(withTitle: "显示详情", action: #selector(showWindow), keyEquivalent: "1").target = self
        windows.addItem(withTitle: "显示小面板", action: #selector(showCompact), keyEquivalent: "2").target = self
        windows.addItem(.separator())
        windows.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.mainMenu = menu
        NSApp.windowsMenu = windows
    }

    private func createWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 658),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "BatteryGuard"
        w.isReleasedWhenClosed = false
        w.delegate = self
        let toolbar = NSToolbar(identifier: "BatteryGuard.Toolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.centeredItemIdentifiers = [pageItem]
        w.toolbarStyle = .unified
        w.toolbar = toolbar
        let host = NSHostingController(rootView: ContentView(pages: pages))
        host.sizingOptions = [.minSize]
        w.contentViewController = host
        w.contentMinSize = NSSize(width: 460, height: 360)
        w.setContentSize(NSSize(width: 620, height: 658))
        w.center()
        w.setFrameAutosaveName("BatteryGuard.Detail.2")
        return w
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, pageItem, .flexibleSpace, panelItem]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == pageItem {
            let group = NSToolbarItemGroup(itemIdentifier: id, titles: ["使用记录", "控制与健康"],
                                           selectionMode: .selectOne, labels: nil, target: self,
                                           action: #selector(selectPage(_:)))
            group.role = .tabs
            group.label = "电池详情"
            group.selectedIndex = pages.index
            group.visibilityPriority = .user
            return group
        }
        guard id == panelItem else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = "返回小面板"
        item.toolTip = "返回小面板（⌘2）"
        item.image = NSImage(systemSymbolName: "menubar.arrow.up.rectangle", accessibilityDescription: item.label)
            ?? NSImage(systemSymbolName: "menubar.rectangle", accessibilityDescription: item.label)
        item.target = self
        item.action = #selector(showCompact)
        return item
    }

    @objc private func selectPage(_ sender: Any) {
        guard let group = window?.toolbar?.items.first(where: { $0.itemIdentifier == pageItem }) as? NSToolbarItemGroup,
              (0...1).contains(group.selectedIndex) else { return }
        pages.index = group.selectedIndex
    }

    private func updateVisibility() {
        let visible = window.map { $0.isVisible && !$0.isMiniaturized && !NSApp.isHidden } ?? false
        if pages.visible != visible { pages.visible = visible }
        Engine.shared.setPanelVisible(panel?.isVisible == true || visible)
    }

    @objc private func toggleCompact() {
        if panel.isVisible { dismissCompact() } else { presentCompact() }
    }

    @objc private func spaceChanged(_ note: Notification) { dismissCompact() }

    private func presentCompact() {
        guard !terminating, let button = statusItem.button, !panel.isVisible else { return }
        let openingTime = NSApp.currentEvent?.timestamp ?? ProcessInfo.processInfo.systemUptime
        panel.present(below: button)
        guard panel.isVisible else { return }
        button.highlight(true)
        watchOutsideClicks(after: openingTime)
        updateVisibility()
    }

    private func dismissCompact() {
        stopWatchingClicks()
        guard panel?.isVisible == true else { return }
        panel.orderOut(nil)
        statusItem.button?.highlight(false)
        updateVisibility()
    }

    private func watchOutsideClicks(after openingTime: TimeInterval) {
        stopWatchingClicks()
        let mouse: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: mouse.union(.keyDown)) { [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    self.dismissCompact()
                    return nil
                }
                return event
            }
            if let target = event.window {
                if target === self.panel { return event }
                if target === self.statusItem.button?.window && event.type == .leftMouseDown { return event }
            }
            self.dismissCompact()
            return event
        }
        // 只接收其他应用的鼠标按下，原点击仍由目标应用处理。
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouse) { [weak self] event in
            guard let self, self.panel.isVisible, event.timestamp > openingTime else { return }
            self.dismissCompact()
        }
    }

    private func stopWatchingClicks() {
        if let token = localClickMonitor { NSEvent.removeMonitor(token); localClickMonitor = nil }
        if let token = outsideClickMonitor { NSEvent.removeMonitor(token); outsideClickMonitor = nil }
    }

    @objc private func openAppearance() {
        dismissCompact()
        if let url = URL(string: "x-apple.systempreferences:com.apple.Appearance-Settings.extension"),
           NSWorkspace.shared.open(url) { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }

    @objc private func showCompact() {
        window?.orderOut(nil)
        presentCompact()
    }

    func applicationDidResignActive(_ notification: Notification) { dismissCompact() }
    func applicationDidChangeScreenParameters(_ notification: Notification) {
        if panel?.isVisible == true && panel.screen == nil { dismissCompact() }
    }
    func windowDidMiniaturize(_ notification: Notification) { updateVisibility() }
    func windowDidDeminiaturize(_ notification: Notification) { updateVisibility() }
    func applicationDidHide(_ notification: Notification) {
        if ownsController { dismissCompact(); updateVisibility() }
    }
    func applicationDidUnhide(_ notification: Notification) { if ownsController { updateVisibility() } }

    @objc private func showWindow() {
        guard ownsController, !terminating else { return }
        dismissCompact()
        if window == nil { window = createWindow() }
        NSApp.activate()
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        updateVisibility()
        Engine.shared.refreshSystemHealth()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showWindow() }
        return true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        updateVisibility()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard ownsController else { return .terminateNow }
        guard !terminating else { return .terminateLater }
        terminating = true
        dismissCompact()
        window?.ignoresMouseEvents = true
        Engine.shared.restoreBeforeQuit {
            DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    _ = DockVisibilityToggle.apply(Store.shared.showInDock)
    withExtendedLifetime(delegate) { app.run() }
}
