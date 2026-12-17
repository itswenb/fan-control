import Foundation
import Darwin
import IOKit
import SiliconScopeCore
#if SWIFT_PACKAGE
import FanCore
#endif

public enum HardwareError: Error, LocalizedError {
    case unavailable, connection(Int32), command(Int32, UInt8), invalidResponse
    public var errorDescription: String? {
        switch self {
        case .unavailable: "未找到 AppleSMC，当前环境可能不支持硬件监控。"
        case .connection(let code): "无法访问硬件服务（\(code)）。当前系统或权限可能限制了访问。"
        case .command(let code, let result): "硬件读取失败（\(code)/\(result)）。"
        case .invalidResponse: "硬件返回的数据格式无法识别。"
        }
    }
}

protocol SMCTransport: AnyObject {
    func read(_ key: String) throws -> (type: String, bytes: [UInt8])
    func write(_ key: String, bytes: [UInt8]) throws
    func reopen() throws
}

/// 读取和控制共用消息布局。上层只读实例不开放任何写入能力。
/// 80 字节消息布局参考 SMCKit；使用显式偏移，避免 Swift 结构体布局变化。
private final class SMCConnection: SMCTransport {
    private var port: io_connect_t = 0
    private var metadata: [String: (size: Int, type: String)] = [:]
    private var unavailableKeys = Set<String>()
    private let diagnostics: SleepDiagnosticLog?

    init(diagnostics: SleepDiagnosticLog? = nil) throws {
        self.diagnostics = diagnostics
        try reopen()
    }

    func reopen() throws {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { throw HardwareError.unavailable }
        defer { IOObjectRelease(service) }
        var freshPort: io_connect_t = 0
        let result = IOServiceOpen(service, mach_task_self_, 0, &freshPort)
        guard result == KERN_SUCCESS else { throw HardwareError.connection(result) }
        if port != 0 { IOServiceClose(port) }
        port = freshPort
        metadata.removeAll()
        unavailableKeys.removeAll()
    }

    deinit { if port != 0 { IOServiceClose(port) } }

    private func call(command: UInt8, key: UInt32 = 0, size: UInt32 = 0, index: UInt32 = 0, payload: [UInt8] = []) throws -> [UInt8] {
        var input = [UInt8](repeating: 0, count: 80)
        func put(_ value: UInt32, at offset: Int) {
            for byte in 0..<4 { input[offset + byte] = UInt8(truncatingIfNeeded: value >> (byte * 8)) }
        }
        put(key, at: 0); put(size, at: 28); put(index, at: 44)
        input[42] = command
        guard payload.count <= 32 else { throw HardwareError.invalidResponse }
        for (index, byte) in payload.enumerated() { input[48 + index] = byte }
        var output = [UInt8](repeating: 0, count: 80)
        var outputSize = 80
        let started = diagnostics == nil ? 0 : ProcessInfo.processInfo.systemUptime
        var cpuStart = timespec()
        let haveCPUStart = diagnostics != nil && clock_gettime(CLOCK_THREAD_CPUTIME_ID, &cpuStart) == 0
        let result = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                IOConnectCallStructMethod(port, 2, source.baseAddress, 80, destination.baseAddress, &outputSize)
            }
        }
        if let diagnostics {
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            if elapsed >= 0.5 {
                var cpuEnd = timespec()
                let cpu = haveCPUStart && clock_gettime(CLOCK_THREAD_CPUTIME_ID, &cpuEnd) == 0
                    ? Double(cpuEnd.tv_sec - cpuStart.tv_sec) + Double(cpuEnd.tv_nsec - cpuStart.tv_nsec) / 1_000_000_000 : -1
                diagnostics.event("smc", "call.slow", "command=\(command) key=\(SMCCodec.string(key)) elapsed=\(elapsed) threadCPU=\(cpu) result=\(result)", error: true)
            }
        }
        guard result == KERN_SUCCESS else { throw HardwareError.command(result, 0) }
        guard outputSize == 80 else { throw HardwareError.invalidResponse }
        guard output[40] == 0 else { throw HardwareError.command(result, output[40]) }
        return output
    }

    private func integer(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << ($1 * 8) }
    }

    func info(_ key: String) throws -> (size: Int, type: String) {
        if let cached = metadata[key] { return cached }
        guard !unavailableKeys.contains(key), let code = SMCCodec.fourCC(key) else { throw HardwareError.invalidResponse }
        do {
            let packet = try call(command: 9, key: code)
            let size = Int(integer(packet, at: 28))
            guard (1...32).contains(size) else { throw HardwareError.invalidResponse }
            let entry = (size: size, type: SMCCodec.string(integer(packet, at: 32)))
            metadata[key] = entry
            return entry
        } catch HardwareError.command(_, 132) {
            unavailableKeys.insert(key)
            throw HardwareError.invalidResponse
        }
    }

    func read(_ key: String) throws -> (type: String, bytes: [UInt8]) {
        let metadata = try info(key)
        guard let code = SMCCodec.fourCC(key) else { throw HardwareError.invalidResponse }
        let packet = try call(command: 5, key: code, size: UInt32(metadata.size))
        return (metadata.type, Array(packet[48..<(48 + metadata.size)]))
    }

    func write(_ key: String, bytes: [UInt8]) throws {
        let metadata = try info(key)
        guard let code = SMCCodec.fourCC(key), bytes.count == metadata.size else { throw HardwareError.invalidResponse }
        _ = try call(command: 6, key: code, size: UInt32(bytes.count), payload: bytes)
    }
}

extension SMCTransport {
    func reopen() throws {}

    func number(_ key: String) -> Double? {
        guard let value = try? read(key) else { return nil }
        return SMCCodec.decode(type: value.type, bytes: value.bytes)
    }

    /// SMC 写命令返回成功不代表值已锁存：实测模式键锁存需 50~200ms、Tg 目标键约 200ms。
    /// 写后立即回读会拿到旧值造成误判，因此轮询回读，命中目标值(带容差)才算确认。
    /// 默认窗口 20×50ms=1s，远大于实测最慢 200ms，且在客户端 XPC 5s 超时内。
    func confirmValue(_ key: String, target: Double, tolerance: Double, tries: Int = 20, stepMicros: UInt32 = 50_000) -> Bool {
        for attempt in 0..<tries {
            if let value = number(key), abs(value - target) <= tolerance { return true }
            if attempt < tries - 1 { usleep(stepMicros) }
        }
        return false
    }

    func confirmMode(_ control: SMCFanControl, expected: FanMode) -> Bool {
        for attempt in 0..<20 {
            if let value = try? read(control.modeKey), control.mode(from: value) == expected { return true }
            if attempt < 19 { usleep(50_000) }
        }
        return false
    }
}

/// 不跨执行器共享。读写服务各自持有独立连接。
public final class SMCDevice: FanControlDriver {
    private var connection: (any SMCTransport)?
    private var temperatureSampler: TemperatureSampler?
    private let monitoringTemperatures: ((Date) -> [SensorReading])?
    private let hidTemperatures: () -> [(name: String, celsius: Double)]
    private let model = SMCDevice.systemString("hw.model")
    private let chip = SMCDevice.systemString("machdep.cpu.brand_string")
    private let allowWrites: Bool
    private let uptime: () -> TimeInterval
    private var supportedFans = Set<String>()
    // 只用于判断是否需要重读。当前轮的可写能力仍由 supportedFans 和实时反馈决定。
    private var knownControlFans = Set<String>()
    private var controlFanMetadata: (uptime: TimeInterval, fans: [FanReading])?
    private var controlDescriptors: [String: SMCFanControl] = [:]
    private var temperatureLayout: (readings: [SensorReading], sources: [ControlTemperatureSource])?

    public init(allowWrites: Bool = false) {
        self.allowWrites = allowWrites
        uptime = { ProcessInfo.processInfo.systemUptime }
        monitoringTemperatures = nil
        hidTemperatures = { HIDSensorReader.read() }
    }

    // 测试替身必须显式传入，测试控制和恢复路径时不会打开真实 SMC。
    init(allowWrites: Bool, connection: any SMCTransport, monitoringTemperatures: @escaping (Date) -> [SensorReading],
         hidTemperatures: @escaping () -> [(name: String, celsius: Double)] = { [] },
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.allowWrites = allowWrites; self.connection = connection
        self.monitoringTemperatures = monitoringTemperatures; self.hidTemperatures = hidTemperatures
        self.uptime = uptime
    }

    public var controlAvailable: Bool {
        allowWrites && !supportedFans.isEmpty
    }

    public func reset() {
        connection = nil; temperatureSampler = nil
        supportedFans = []
        knownControlFans = []
        controlFanMetadata = nil
        controlDescriptors = [:]
        temperatureLayout = nil
    }

    public func refreshTemperatureCatalog() { temperatureLayout = nil }

    public func snapshot() throws -> HardwareSnapshot {
        var snapshot = try fanSnapshot(includeNames: true)
        if let layout = temperatureLayout, let connection {
            let readings = try readTemperatures(layout.sources, connection: connection)
            if readings.allSatisfy({ $0.celsius != nil }) {
                snapshot.sensors = zip(layout.readings, readings).map { previous, reading in
                    var value = reading
                    value.name = previous.name
                    return value
                }
                snapshot.timestamp = Date()
                return snapshot
            }
            // 测点不可读或失真时仍交给库选择 HID/SMC fallback，不发布缓存温度。
        }
        if let monitoringTemperatures {
            snapshot.sensors = monitoringTemperatures(Date())
        } else {
            let sampler = temperatureSampler ?? TemperatureSampler()
            temperatureSampler = sampler
            snapshot.sensors = TemperatureAdapter.readings(from: sampler.sample(), at: Date())
        }
        if !snapshot.sensors.isEmpty {
            let policies = snapshot.sensors.map { FanPolicy(fanID: "", mode: .sensor, sensorID: $0.id) }
            if let sorted = try? ControlTemperatureSource.resolve(policies, in: snapshot) {
                let sources = snapshot.sensors.compactMap { sensor in sorted.first { $0.id == sensor.id } }
                temperatureLayout = (snapshot.sensors, sources)
            }
        }
        snapshot.timestamp = Date()
        return snapshot
    }

    public func controlSnapshot(temperatureSources: [ControlTemperatureSource]) throws -> HardwareSnapshot {
        let started = uptime()
        let connection = try openConnection()
        knownControlFans.formUnion(supportedFans)
        var snapshot: HardwareSnapshot
        if let cached = controlFanMetadata, started >= cached.uptime, started - cached.uptime < 300 {
            let fans = try cached.fans.map { old in
                let sampledAt = Date(), phaseStarted = uptime()
                var modeValue: SMCFanControl.Value?, targetValue: SMCFanControl.Value?
                let control = SMCFanControl.discover(fanID: old.id) { key in
                    let value = try? connection.read(key)
                    if key == old.id + "Tg" { targetValue = value } else { modeValue = value }
                    return value
                }
                guard uptime() - phaseStarted <= 3 else { throw ControlError.samplingInterrupted }
                controlDescriptors[old.id] = control
                let mode = control.flatMap { descriptor in modeValue.flatMap { descriptor.mode(from: $0) } }
                return FanReading(id: old.id, name: old.name, rpm: nil, minimum: old.minimum, maximum: old.maximum,
                                  mode: mode, target: mode == .fixed ? targetValue.flatMap { SMCCodec.decode(type: $0.type, bytes: $0.bytes) } : nil,
                                  controlSupported: old.validRange.map { control?.supports(range: $0) == true } ?? false,
                                  controlSampledAt: sampledAt)
            }
            supportedFans = Set(fans.filter(\.controlSupported).map(\.id))
            snapshot = HardwareSnapshot(model: model, chip: chip, source: .live, fans: fans, sensors: [], timestamp: Date())
        } else {
            snapshot = try fanSnapshot(includeNames: false, includeRPM: false)
            if snapshot.fanCountKnown && snapshot.fans.allSatisfy({ $0.controlSupported && $0.validRange != nil }) {
                controlFanMetadata = (uptime(), snapshot.fans)
            }
        }
        // 已识别的模式或目标键可能短暂不可读。每轮至多重开一次，清除负缓存并重新核对全部风扇。
        var reopened = false
        func refreshConnection() throws {
            try connection.reopen()
            reopened = true
            controlFanMetadata = nil; controlDescriptors = [:]
            snapshot = try fanSnapshot(includeNames: false, includeRPM: false)
        }
        if !knownControlFans.isSubset(of: supportedFans) { try refreshConnection() }
        // 温度的预算从实际采温开始，静态能力读取不消耗温度有效期。
        var temperatureStarted = uptime()
        func checkTemperatureDeadline() throws {
            guard uptime() - temperatureStarted <= 3 else { throw ControlError.samplingInterrupted }
        }
        if !temperatureSources.isEmpty {
            snapshot.sensors = try readTemperatures(temperatureSources, connection: connection,
                                                     reportReadFailure: reopened, checkDeadline: checkTemperatureDeadline)
            if !reopened && snapshot.sensors.contains(where: { !$0.isFresh(at: Date()) }) {
                try refreshConnection()
                temperatureStarted = uptime()
                snapshot.sensors = try readTemperatures(temperatureSources, connection: connection,
                                                         reportReadFailure: true, checkDeadline: checkTemperatureDeadline)
            }
        }
        guard snapshot.fans.allSatisfy({ $0.mode == nil || $0.isControlFresh(at: Date()) }) else { throw ControlError.samplingInterrupted }
        snapshot.timestamp = Date()
        return snapshot
    }

    /// 后台监控只读 RPM 和额外选择的测点。 / Background telemetry reads RPM and explicitly selected extra sensors.
    public func telemetrySnapshot(temperatureSources: [ControlTemperatureSource]) throws -> HardwareSnapshot {
        let connection = try openConnection(), current = uptime()
        if controlFanMetadata == nil || current - (controlFanMetadata?.uptime ?? 0) >= 300 {
            let snapshot = try fanSnapshot(includeNames: false)
            guard snapshot.fanCountKnown else { return snapshot }
            controlFanMetadata = (current, snapshot.fans)
        }
        let fans = (controlFanMetadata?.fans ?? []).map { old in
            let sampledAt = Date()
            let rpm = connection.number(old.id + "Ac").flatMap { (0...30_000).contains($0) ? $0 : nil }
            return FanReading(id: old.id, name: old.name, rpm: rpm, minimum: old.minimum, maximum: old.maximum,
                              sampledAt: rpm == nil ? nil : sampledAt, controlSupported: old.controlSupported)
        }
        return HardwareSnapshot(model: model, chip: chip, source: .live, fans: fans,
                                sensors: try readTemperatures(temperatureSources, connection: connection), timestamp: Date())
    }

    private func readTemperatures(_ temperatureSources: [ControlTemperatureSource], connection: any SMCTransport,
                                  reportReadFailure: Bool = false,
                                  checkDeadline: () throws -> Void = {}) throws -> [SensorReading] {
        let keys = Set(temperatureSources.flatMap(\.keys))
        func isSMCKey(_ key: String) -> Bool { key.hasPrefix("T") && SMCCodec.fourCC(key) != nil }
        var values: [String: (celsius: Double, date: Date)] = [:]
        for key in keys where isSMCKey(key) {
            try checkDeadline()
            // 阻塞读取何时取得值无法证明；以调用开始时间作为保守上界。 / A blocked read may have obtained its value before returning.
            let sampledAt = Date()
            // 区分传输中断和读到了不可信的数值，后者仍须停止调速。
            if let raw = try? connection.read(key) {
                if let value = SMCCodec.decode(type: raw.type, bytes: raw.bytes) { values[key] = (value, sampledAt) }
            } else if reportReadFailure {
                throw ControlError.temperatureReadInterrupted
            }
            try checkDeadline()
        }
        // 只有所选源含 HID 测点时才调用库；库目前按批次读取 HID，结果仅保留所需项。
        if keys.contains(where: { !isSMCKey($0) }) {
            try checkDeadline()
            let sampledAt = Date()
            for value in hidTemperatures() where keys.contains(value.name) && value.celsius.isFinite {
                values[value.name] = (value.celsius, sampledAt)
            }
            try checkDeadline()
        }
        return temperatureSources.map { source in
            let category: SensorCategory
            switch source.group {
            case .cpu: category = .cpu
            case .gpu: category = .gpu
            case .memory: category = .memory
            case .battery: category = .battery
            case .storage, .other: category = .other
            }
            let readings = source.keys.compactMap { values[$0] }
            let valid = !readings.isEmpty && readings.count == source.keys.count && readings.allSatisfy {
                $0.celsius > category.plausibleFloorCelsius && $0.celsius < 130
            }
            // 平均值缺少任何成员都失效，不能用较冷的剩余测点降低目标转速。
            return SensorReading(id: source.id, name: source.id, group: source.group,
                                 celsius: valid ? readings.reduce(0) { $0 + $1.celsius } / Double(readings.count) : nil,
                                 sampledAt: valid ? readings.map(\.date).min() : nil)
        }
    }

    private func openConnection() throws -> any SMCTransport {
        if connection == nil { connection = try SMCConnection(diagnostics: allowWrites ? .helper : nil) }
        guard let connection else { throw HardwareError.unavailable }
        return connection
    }

    private func fanSnapshot(includeNames: Bool, includeRPM: Bool = true, checkDeadline: () throws -> Void = {}) throws -> HardwareSnapshot {
        let connection = try openConnection()
        let now = Date()
        try checkDeadline()
        let countValue = connection.number("FNum")
        try checkDeadline()
        let fanCountKnown = countValue.map { (0...16).contains($0) && $0.rounded() == $0 } ?? false
        supportedFans = []
        let fans = try (0..<(fanCountKnown ? Int(countValue ?? 0) : 0)).map { index in
            try checkDeadline()
            let id = "F" + String(index, radix: 16, uppercase: true)
            let fan = try readFan(id: id, connection: connection, at: now, includeName: includeNames, includeRPM: includeRPM, checkDeadline: checkDeadline)
            try checkDeadline()
            if fan.controlSupported { supportedFans.insert(id) }
            return fan
        }
        let notice = !fanCountKnown ? "无法确认风扇数量；这不代表设备没有风扇。" : nil
        return HardwareSnapshot(model: model, chip: chip, source: .live, fans: fans,
                                sensors: [], timestamp: now, fanCountKnown: fanCountKnown, notice: notice)
    }

    private func readFan(id: String, connection: any SMCTransport, at now: Date, includeName: Bool = false, includeRPM: Bool = true,
                         checkDeadline: () throws -> Void = {}) throws -> FanReading {
        let rpm = includeRPM ? connection.number(id + "Ac").flatMap { (0...30_000).contains($0) ? $0 : nil } : nil
        try checkDeadline()
        let controlStarted = Date(), phaseStarted = uptime()
        var modeValue: SMCFanControl.Value?, targetValue: SMCFanControl.Value?
        let control = SMCFanControl.discover(fanID: id) { key in
            let value = try? connection.read(key)
            if key == id + "Tg" { targetValue = value } else { modeValue = value }
            return value
        }
        try checkDeadline()
        if !includeRPM, uptime() - phaseStarted > 3 { throw ControlError.samplingInterrupted }
        controlDescriptors[id] = control
        let mode = control.flatMap { control in
            modeValue.flatMap { control.mode(from: $0) }
        }
        var name = id
        if includeName {
            name = SensorCatalog.fanName(id: id, model: model, english: false) ?? "风扇 \((SMCFanControl.fanIndex(id) ?? 0) + 1)"
            if let data = try? connection.read(id + "ID") {
                let bytes = data.type == "{fds" ? Array(data.bytes.dropFirst(4)) : data.bytes
                let text = String(bytes: bytes.prefix(while: { $0 != 0 }), encoding: .utf8)?.trimmingCharacters(in: .whitespaces)
                if let text, !text.isEmpty { name = text }
            }
        }
        let minimum = connection.number(id + "Mn")
        try checkDeadline()
        let maximum = connection.number(id + "Mx")
        try checkDeadline()
        var fan = FanReading(id: id, name: name, rpm: rpm, minimum: minimum,
                             maximum: maximum, mode: mode,
                             target: mode == .fixed ? targetValue.flatMap { SMCCodec.decode(type: $0.type, bytes: $0.bytes) } : nil,
                             sampledAt: rpm == nil ? nil : now, controlSampledAt: controlStarted)
        if let control, let range = fan.validRange, control.supports(range: range) { fan.controlSupported = true }
        return fan
    }

    private static func systemString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "Mac" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return "Mac" }
        return String(decoding: bytes.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    public func setTarget(fanID: String, rpm: Double) throws {
        try setTarget(fanID: fanID, rpm: rpm, beforeWrite: {})
    }

    /// 在模式或目标转速写入前重新验证当前控制意图。 / Revalidate control intent immediately before writing the mode or target.
    public func setTarget(fanID: String, rpm: Double, beforeWrite: () throws -> Void) throws {
        guard allowWrites else { throw ControlError.readOnly }
        var confirmed = false
        defer { if !confirmed { controlFanMetadata = nil; controlDescriptors = [:] } }
        guard SMCFanControl.fanIndex(fanID) != nil else { throw ControlError.missingFan }
        let connection = try openConnection()
        let range: ClosedRange<Double>
        let control: SMCFanControl
        if let cached = controlFanMetadata, uptime() >= cached.uptime, uptime() - cached.uptime < 300,
           let fan = cached.fans.first(where: { $0.id == fanID }), let valid = fan.validRange,
           let descriptor = controlDescriptors[fanID] {
            range = valid; control = descriptor
        } else {
            let fan = FanReading(id: fanID, name: fanID, rpm: nil, minimum: connection.number(fanID + "Mn"), maximum: connection.number(fanID + "Mx"))
            guard let valid = fan.validRange,
                  let descriptor = SMCFanControl.discover(fanID: fanID, read: { try? connection.read($0) }),
                  descriptor.supports(range: valid) else { throw ControlError.unsupportedFan }
            range = valid; control = descriptor
        }
        guard rpm.isFinite, range.contains(rpm),
              let payload = control.targetBytes(rpm: rpm) else { throw ControlError.invalidRPM }
        let current = try connection.read(control.modeKey)
        guard let modeBytes = control.modeBytes(manual: true, current: current) else { throw HardwareError.invalidResponse }
        if control.mode(from: current) != .fixed {
            try beforeWrite()
            try connection.write(control.modeKey, bytes: modeBytes)
            // 模式写入可能异步生效，固件在手动模式生效前可以拒绝目标转速。
            guard connection.confirmMode(control, expected: .fixed) else { throw HardwareError.invalidResponse }
        }
        try beforeWrite()
        try connection.write(control.targetKey, bytes: payload)
        guard connection.confirmValue(control.targetKey, target: rpm, tolerance: 1),
              connection.confirmMode(control, expected: .fixed) else {
            throw HardwareError.invalidResponse
        }
        confirmed = true
    }

    public func restoreAutomatic(fanID: String) throws {
        guard allowWrites else { throw ControlError.readOnly }
        guard SMCFanControl.fanIndex(fanID) != nil else { throw ControlError.missingFan }
        let connection = try openConnection()
        guard let control = SMCFanControl.discover(fanID: fanID, allowModeOnly: true, read: { try? connection.read($0) }),
              let modeBytes = control.modeBytes(manual: false, current: try connection.read(control.modeKey)) else {
            throw ControlError.unsupportedFan
        }
        try connection.write(control.modeKey, bytes: modeBytes)
        // 先确认系统接管，避免手动模式仍生效时写入零转速。
        guard connection.confirmMode(control, expected: .automatic) else { throw HardwareError.invalidResponse }
        if let zero = control.targetBytes(rpm: 0) {
            try connection.write(control.targetKey, bytes: zero)
            guard connection.confirmMode(control, expected: .automatic) else { throw HardwareError.invalidResponse }
        }
    }
}

public actor SMCReader {
    private let executor = BlockingSerialExecutor(label: "com.itswenb.fancontrol.monitor-worker")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }
    private let device = SMCDevice()
    public init() {}
    public func reset() { device.reset() }
    public func refreshTemperatureCatalog() { device.refreshTemperatureCatalog() }
    public func sample() throws -> HardwareSnapshot { try device.snapshot() }
    public func sample(temperatureSources: [ControlTemperatureSource]) throws -> HardwareSnapshot {
        var control = try device.controlSnapshot(temperatureSources: temperatureSources)
        let telemetry = try device.telemetrySnapshot(temperatureSources: [])
        for index in control.fans.indices {
            if let reading = telemetry.fans.first(where: { $0.id == control.fans[index].id }) {
                control.fans[index].rpm = reading.rpm
                control.fans[index].sampledAt = reading.sampledAt
            }
        }
        return control
    }
    public func sampleTelemetry(temperatureSources: [ControlTemperatureSource]) throws -> HardwareSnapshot {
        try device.telemetrySnapshot(temperatureSources: temperatureSources)
    }
}
