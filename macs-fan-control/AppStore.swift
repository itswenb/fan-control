import AppKit
import DeviceHardware
import Foundation
import Observation
import ServiceManagement
import UniformTypeIdentifiers
#if SWIFT_PACKAGE
import FanCore
import FanHardware
#endif

protocol HardwareSampling: Sendable {
    func sample() async throws -> HardwareSnapshot
    func sample(temperatureSources: [ControlTemperatureSource]) async throws -> HardwareSnapshot
    func sampleTelemetry(temperatureSources: [ControlTemperatureSource]) async throws -> HardwareSnapshot
    func refreshTemperatureCatalog() async
    func reset() async
}

extension HardwareSampling {
    func sample(temperatureSources: [ControlTemperatureSource]) async throws -> HardwareSnapshot { try await sample() }
    func sampleTelemetry(temperatureSources: [ControlTemperatureSource]) async throws -> HardwareSnapshot { try await sample(temperatureSources: temperatureSources) }
    func refreshTemperatureCatalog() async {}
}

extension SMCReader: HardwareSampling {}

private enum ControlSamplingError: LocalizedError {
    case timeout, pending
    var errorDescription: String? {
        switch self {
        case .timeout: "硬件读取超时，未应用新策略。"
        case .pending: "上一次硬件读取尚未结束，请稍后重试。"
        }
    }
}

@MainActor
private final class ControlSampleReply {
    private var continuation: CheckedContinuation<HardwareSnapshot, any Error>?
    var timeout: Task<Void, Never>?
    init(_ continuation: CheckedContinuation<HardwareSnapshot, any Error>) { self.continuation = continuation }
    func finish(_ result: Result<HardwareSnapshot, any Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        continuation.resume(with: result)
    }
}

enum AppLanguage: String, Codable, CaseIterable { case system, chinese, english }
enum MenuDisplay: String, Codable, CaseIterable { case none, temperature, fan, both }
enum SleepPreventionMode { case off, keepAwake, includingClosedLid }

struct AppSettings: Codable {
    var unit: TemperatureUnit = .celsius
    var precise = true
    var language: AppLanguage = .system
    var showMenuIcon = true
    var animateMenuIcon = true
    var menuDisplay: MenuDisplay = .both
    var sensorID: String = ""
    var fanID: String = ""

    init() {}

    private enum CodingKeys: String, CodingKey {
        case unit, precise, language, showMenuIcon, animateMenuIcon, menuDisplay, sensorID, fanID
    }

    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        unit = try values.decodeIfPresent(TemperatureUnit.self, forKey: .unit) ?? unit
        precise = try values.decodeIfPresent(Bool.self, forKey: .precise) ?? precise
        language = try values.decodeIfPresent(AppLanguage.self, forKey: .language) ?? language
        animateMenuIcon = try values.decodeIfPresent(Bool.self, forKey: .animateMenuIcon) ?? animateMenuIcon
        sensorID = try values.decodeIfPresent(String.self, forKey: .sensorID) ?? sensorID
        fanID = try values.decodeIfPresent(String.self, forKey: .fanID) ?? fanID
        let savedDisplay = try values.decodeIfPresent(String.self, forKey: .menuDisplay)
        if savedDisplay == "icon" {
            // 兼容旧版“仅图标”选项，不改变用户已有的菜单栏外观。
            menuDisplay = .none
            showMenuIcon = true
        } else {
            menuDisplay = savedDisplay.flatMap(MenuDisplay.init(rawValue:)) ?? menuDisplay
            showMenuIcon = try values.decodeIfPresent(Bool.self, forKey: .showMenuIcon) ?? (savedDisplay == nil)
        }
        if menuDisplay == .none { showMenuIcon = true }
    }
}

struct DiagnosticEvent: Identifiable {
    let id = UUID()
    let date = Date()
    let message: String
    let isError: Bool
}

/// 稳定的硬件信息与实时读数分开观察，避免每次采样重建窗口和菜单。
struct HardwareOverview: Equatable {
    let model: String
    let chip: String
    let source: DataSource
    let hasFans: Bool
    let fanCountKnown: Bool
    let canControlFans: Bool
    let hasManualFan: Bool
    let hasUnknownFanMode: Bool
}

struct SensorDescriptor: Identifiable, Equatable {
    let id: String
    let name: String
    let group: SensorGroup
}

struct FanDescriptor: Identifiable, Equatable {
    let id: String
    let name: String
    let minimum: Double?
    let maximum: Double?
    let controlSupported: Bool

    init(_ fan: FanReading) {
        id = fan.id
        name = fan.name
        minimum = fan.minimum
        maximum = fan.maximum
        controlSupported = fan.controlSupported
    }
}

@MainActor @Observable
final class AppStore {
    var snapshot: HardwareSnapshot? {
        didSet {
            let overview = snapshot.map {
                HardwareOverview(model: $0.model, chip: $0.chip, source: $0.source, hasFans: !$0.fans.isEmpty,
                                 fanCountKnown: $0.fanCountKnown, canControlFans: $0.fans.contains { $0.controlSupported },
                                 hasManualFan: $0.fans.contains { $0.mode == .fixed },
                                 hasUnknownFanMode: $0.fans.contains { $0.mode == nil })
            }
            if hardwareOverview != overview {
                hardwareOverview = overview
                refreshHelperRegistration()
            }
            let catalog = (snapshot?.sensors ?? []).map { SensorDescriptor(id: $0.id, name: $0.name, group: $0.group) }
            if sensorCatalog != catalog { sensorCatalog = catalog }
            let fans = (snapshot?.fans ?? []).map(FanDescriptor.init)
            if fanCatalog != fans { fanCatalog = fans }
            scheduleReadingExpiry()
        }
    }
    private(set) var hardwareOverview: HardwareOverview?
    private(set) var sensorCatalog: [SensorDescriptor] = []
    private(set) var fanCatalog: [FanDescriptor] = []
    private(set) var menuPresented = false
    var now = Date()
    var isLoading = true
    var isSuspended = false { didSet { updateClamshellActivity() } }
    var connectionError: String?
    var alertMessage: String?
    var presets: [FanPreset] = []
    var policies: [FanPolicy] = [] {
        didSet {
            if oldValue.contains(where: { $0.mode != .automatic }) != hasCustomControl { restartHelperPolling() }
        }
    }
    private(set) var displayPolicies: [FanPolicy] = []
    private var helperSessionKnown = false
    var activePresetID: UUID?
    var activeBuiltIn = "automatic"
    var events: [DiagnosticEvent] = []
    var showSavePreset = false
    var showFullSpeed = false
    var showPresets = false
    var showDiagnostics = false
    var showControlSetup = false
    var configurationError: String?
    var loginEnabled = false
    var loginNeedsApproval = false
    var helperAvailable = false
    private(set) var helperStatusPending = false {
        didSet {
            if !helperStatusPending { helperStatusGapStarted = nil; helperStatusDelayed = false }
        }
    }
    private(set) var helperStatusDelayed = false
    var helperMessage = ""
    private(set) var fanSafetyMessage: String?
    var controlPending = false
    var recoveryUnconfirmed = false {
        didSet {
            if oldValue != recoveryUnconfirmed { restartMonitoring(); restartHelperPolling() }
        }
    }
    var helperRegistered = false
    var helperInstalling = false
    var helperConnectionFailed = false
    let sleepControl: SleepInhibitionController
    private(set) var sleepModeChanging = false
    var sleepMode: SleepPreventionMode {
        if sleepControl.isOn { return .includingClosedLid }
        return idleSleepAssertionID == nil ? .off : .keepAwake
    }
    private var idleSleepAssertionID: UInt32?
    var settings: AppSettings {
        didSet {
            if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: "settings") }
            if oldValue.language != settings.language { refreshHelperRegistration() }
            if oldValue.menuDisplay != settings.menuDisplay || oldValue.sensorID != settings.sensorID
                || oldValue.animateMenuIcon != settings.animateMenuIcon {
                restartMonitoring()
                if hasCustomControl { restartHelperPolling() }
            }
        }
    }

    @ObservationIgnored private let reader: any HardwareSampling
    @ObservationIgnored private var pollingTask: Task<Void, Never>?
    @ObservationIgnored private var readingExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var helperPollingTask: Task<Void, Never>?
    @ObservationIgnored private var pollingStatusGeneration: Int?
    @ObservationIgnored private var nextStatusUptime: TimeInterval?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var clamshellActivity: NSObjectProtocol?
    @ObservationIgnored private var sleepRestoreTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var monitoringGeneration = 0
    @ObservationIgnored private var detailedMonitoring = true
    @ObservationIgnored private let deviceIdentity = MacDeviceHardware.deviceHardware.modelIdentifier
    @ObservationIgnored private let deviceModelName = MacDeviceHardware.deviceHardware.modelName
    @ObservationIgnored private var controlRevision = 0
    @ObservationIgnored private var helperStatusCheck = 0
    @ObservationIgnored private var helperConnectedThisLaunch = false
    @ObservationIgnored private var helperStatusGapStarted: TimeInterval?
    @ObservationIgnored private var managedFanStatus = false
    @ObservationIgnored private var managedFanSleep = false
    @ObservationIgnored private var awaitingFanCommand: (sequence: UInt64, configuration: LastControlConfiguration?)?
    @ObservationIgnored private var lastControl: LastControlConfiguration?
    @ObservationIgnored private var startupRestorePending = true {
        didSet {
            // 没有上次自定义策略时，首次状态确认不改变采样需求。
            if oldValue != startupRestorePending, hasSavedFanControl, !recoveryUnconfirmed { restartMonitoring() }
        }
    }
    @ObservationIgnored private var startupRestoreAttempts = 0
    @ObservationIgnored private var lastRestoreSample: Date?
    @ObservationIgnored private var staleWriteRetry = false
    @ObservationIgnored private var nextStaleWriteRetry: TimeInterval = 0
    @ObservationIgnored private var userControlEpoch = 0
    @ObservationIgnored private var pendingAutomaticIntent = false
    @ObservationIgnored private var uncertainApply: LastControlConfiguration?
    @ObservationIgnored private var serviceControlSnapshot: HardwareSnapshot?
    @ObservationIgnored private let repository: PresetRepository
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let helper: any ControlServiceConnection
    @ObservationIgnored private let sleepHelper: any ControlServiceConnection
    @ObservationIgnored private let idleSleepAssertion: IdleSleepAssertion
    @ObservationIgnored private var sleepModeRevision = 0
    @ObservationIgnored private let sleepLog: SleepDiagnosticLog
    @ObservationIgnored private var diagnosticExportPending = false
    @ObservationIgnored private var pendingControlSample: UUID?
    @ObservationIgnored private let controlSampleTimeout: Duration

    init(defaults: UserDefaults = .standard, storageDirectory: URL? = nil,
         reader: any HardwareSampling = SMCReader(), helper: any ControlServiceConnection = HelperClient(),
         sleepLights: (any LidBacklightManaging)? = nil, sleepHelper: (any ControlServiceConnection)? = nil,
         controlSampleTimeout: Duration = .seconds(5), idleSleepAssertion: IdleSleepAssertion = .system) {
        self.defaults = defaults
        self.reader = reader
        self.controlSampleTimeout = controlSampleTimeout
        self.helper = helper
        self.idleSleepAssertion = idleSleepAssertion
        let sleepHelper = sleepHelper ?? (helper is HelperClient ? HelperClient() : helper)
        self.sleepHelper = sleepHelper
        let log = Bundle.main.bundleIdentifier == HelperConstants.appIdentifier ? SleepDiagnosticLog.application : SleepDiagnosticLog()
        self.sleepLog = log
        (helper as? HelperClient)?.diagnostics = log
        (sleepHelper as? HelperClient)?.diagnostics = log
        self.sleepControl = SleepInhibitionController(helper: sleepHelper, lights: sleepLights ?? LidBacklightController(diagnostics: log), diagnostics: log)
        settings = defaults.data(forKey: "settings").flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) } ?? AppSettings()
        lastControl = defaults.data(forKey: "lastControlConfiguration").flatMap {
            try? JSONDecoder().decode(LastControlConfiguration.self, from: $0)
        }
        let directory = storageDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FanControl", isDirectory: true)
        repository = PresetRepository(url: directory.appendingPathComponent("presets.json"))
        do { presets = try repository.load() }
        catch { configurationError = error.localizedDescription }
        refreshLoginStatus()
        refreshHelperRegistration()
        sleepControl.onChange = { [weak self] in self?.updateClamshellActivity() }
        helper.onDisconnect = { [weak self] in
            guard let self else { return }
            self.fanSafetyMessage = nil
            if self.helper === self.sleepHelper { self.sleepControl.disconnected() }
            self.controlRevision += 1
            self.helperAvailable = false
            self.helperStatusPending = false
            self.helperSessionKnown = false
            self.awaitingFanCommand = nil
            if self.managedFanStatus { self.startupRestorePending = false }
            self.displayPolicies = []; self.activePresetID = nil; self.activeBuiltIn = "automatic"
            if self.hasCustomControl || self.controlPending { self.recoveryUnconfirmed = true }
            self.refreshHelperRegistration()
        }
        if helper !== sleepHelper {
            sleepHelper.onDisconnect = { [weak self] in self?.sleepControl.disconnected() }
        }
    }

    var english: Bool {
        settings.language == .english || (settings.language == .system && !(Locale.preferredLanguages.first ?? "en").hasPrefix("zh"))
    }
    func text(_ chinese: String, _ english: String) -> String { self.english ? english : chinese }
    var canControl: Bool { helperAvailable && snapshot != nil && !isSuspended && connectionError == nil && !controlPending && !recoveryUnconfirmed }
    private var helperStatusSyncMessage: String { text("正在同步控制服务状态…", "Syncing control service status…") }
    var canRegisterHelper: Bool {
        helper.bundled && helper.signed
    }
    var currentPresets: [FanPreset] { presets.filter { $0.source == .live && $0.model == hardwareOverview?.model } }
    var dailyPresetName: String { text("系统（日常使用）", "System (Daily Usage)") }

    // 内置曲线只参与选择与恢复，不写入用户的预设文件。切换语言、重启后沿用同一选择。
    private static let mediumLoadID = UUID(uuidString: "2DEB7B00-5079-4B6B-8E4D-ADBA5B7D5568")!
    private static let highLoadID = UUID(uuidString: "CB389F7E-B81F-4028-9DF5-16F424826DB3")!
    var loadPresets: [FanPreset] {
        guard let hardwareOverview, hardwareOverview.source == .live, hardwareOverview.fanCountKnown,
              sensorCatalog.contains(where: { $0.id == SensorCatalog.cpuAverageKey && $0.group == .cpu }),
              sensorCatalog.contains(where: { $0.group == .cpu && SensorCatalog.averageRank(key: $0.id) == nil })
        else { return [] }
        let fans = fanCatalog.filter(\.controlSupported)
        guard !fans.isEmpty else { return [] }
        func curve(_ id: UUID, _ name: String, low: Double, high: Double) -> FanPreset {
            let policies = fans.map {
                FanPolicy(fanID: $0.id, mode: .sensor, sensorID: SensorCatalog.cpuAverageKey, low: low, high: high)
            }
            return FanPreset(id: id, name: name, model: hardwareOverview.model, source: .live, policies: policies)
        }
        return [
            curve(Self.mediumLoadID, text("中负载", "Medium Load"), low: 60, high: 90),
            curve(Self.highLoadID, text("高负载", "High Load"), low: 55, high: 85)
        ]
    }

    func loadPresetSummary(_ preset: FanPreset) -> String {
        guard let rule = preset.policies.first, let low = rule.low, let high = rule.high else { return "" }
        let range = String(format: "%.0f–%.0f%@", settings.unit.display(low), settings.unit.display(high), settings.unit.symbol)
        let task = preset.id == Self.mediumLoadID ? text("多任务、间歇编译", "Multitasking and short builds")
                                                : text("持续编译、CPU 密集计算", "Long builds and CPU-intensive work")
        return task + text(" · CPU 平均温度 ", " · CPU average ") + range
    }

    private var selectablePresets: [FanPreset] { currentPresets + loadPresets }
    var hasCustomControl: Bool { policies.contains { $0.mode != .automatic } }
    var activePresetName: String {
        if recoveryUnconfirmed { return text("恢复未确认", "Recovery unconfirmed") }
        if helperRegistered && !helperSessionKnown {
            return helperStatusPending ? text("正在同步…", "Syncing…") : text("控制状态未确认", "Control state unconfirmed")
        }
        if hasCustomControl && displayPolicies.isEmpty { return text("等待新读数", "Waiting for readings") }
        if let activePresetID, let preset = selectablePresets.first(where: { $0.id == activePresetID }) { return preset.name }
        if activeBuiltIn == "full" { return text("全速散热", "Full speed") }
        if displayPolicies.contains(where: { $0.mode != .automatic }) { return text("自定义 · 未保存", "Custom · Unsaved") }
        if hardwareOverview?.hasManualFan == true { return text("外部手动控制", "External control") }
        if hardwareOverview == nil || hardwareOverview?.hasUnknownFanMode == true { return text("模式未确认", "Mode unconfirmed") }
        return dailyPresetName
    }
    var deviceName: String {
        guard let hardwareOverview else { return text("这台 Mac", "This Mac") }
        return deviceIdentity == hardwareOverview.model && deviceModelName != "Unknown" && !deviceModelName.isEmpty ? deviceModelName : hardwareOverview.model
    }
    var selectedSensor: SensorReading? {
        guard let sensors = snapshot?.sensors else { return nil }
        return settings.sensorID.isEmpty ? (sensors.first(where: { $0.group == .cpu && $0.isFresh(at: now) }) ?? sensors.first(where: { $0.isFresh(at: now) })) : sensors.first(where: { $0.id == settings.sensorID })
    }
    var selectedFan: FanReading? {
        guard let fans = snapshot?.fans else { return nil }
        return settings.fanID.isEmpty ? fans.first : fans.first(where: { $0.id == settings.fanID })
    }
    var menuLines: [String] {
        func temperature() -> String { selectedSensor.map { formattedTemperature($0.celsius, fresh: $0.isFresh(at: now)) } ?? "—" }
        func rpm() -> String { (selectedFan.map { formattedRPM($0.rpm, fresh: $0.isFresh(at: now)) } ?? "—") + " RPM" }
        switch settings.menuDisplay {
        case .none: return []
        case .temperature: return [temperature()]
        case .fan: return [rpm()]
        case .both: return [temperature(), rpm()]
        }
    }
    var menuTitle: String { menuLines.joined(separator: "\n") }
    var menuFanSpeed: Double {
        let fans = snapshot?.fans ?? []
        guard !fans.isEmpty, fans.allSatisfy({ $0.isFresh(at: now) && $0.maximum?.isFinite == true && ($0.maximum ?? 0) > 0 }) else { return 0 }
        let current = fans.reduce(0.0) { $0 + ($1.rpm ?? 0) }
        let maximum = fans.reduce(0.0) { $0 + ($1.maximum ?? 0) }
        return min(max(current / maximum, 0), 1)
    }

    func formattedTemperature(_ value: Double?, fresh: Bool = true) -> String {
        guard fresh, let value, value.isFinite else { return "—" }
        return String(format: settings.precise ? "%.1f%@" : "%.0f%@", settings.unit.display(value), settings.unit.symbol)
    }
    func formattedRPM(_ value: Double?, fresh: Bool = true) -> String {
        guard fresh, let value, value.isFinite else { return "—" }
        return String(format: "%.0f", value)
    }
    func modeName(_ mode: FanMode?) -> String {
        switch mode {
        case .automatic: text("系统", "System")
        case .fixed: text("固定转速", "Fixed speed")
        case .sensor: text("温度调速", "Sensor based")
        case nil: text("模式未确认", "Mode unconfirmed")
        }
    }
    func groupName(_ group: SensorGroup) -> String {
        switch group {
        case .cpu: "CPU"
        case .gpu: "GPU"
        case .memory: text("内存", "Memory")
        case .battery: text("电池", "Battery")
        case .storage: text("存储", "Storage")
        case .other: text("其他传感器", "Other sensors")
        }
    }
    func fanName(_ fan: FanReading) -> String {
        fanName(FanDescriptor(fan))
    }

    func fanName(_ fan: FanDescriptor) -> String {
        if let name = SensorCatalog.fanName(id: fan.id, model: hardwareOverview?.model ?? "", english: english) { return name }
        guard english else { return fan.name }
        if fan.name == "左侧风扇" { return "Left fan" }
        if fan.name == "右侧风扇" { return "Right fan" }
        return fan.name.replacingOccurrences(of: "风扇 ", with: "Fan ")
    }
    func sensorName(_ sensor: SensorReading) -> String {
        SensorCatalog.syntheticName(key: sensor.id, english: english) ?? sensor.name
    }

    func sensorName(_ sensor: SensorDescriptor) -> String {
        SensorCatalog.syntheticName(key: sensor.id, english: english) ?? sensor.name
    }

    func start() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--capture-preview") { return }
        #endif
        guard !started else { return }
        started = true
        sleepLog.event("app", "process.start", "version=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown") protocol=\(HelperConstants.protocolVersion) OS=\(ProcessInfo.processInfo.operatingSystemVersionString) model=\(deviceIdentity)")
        sleepControl.start()
        beginPolling()
    }

    private func beginPolling(resetReader: Bool = false) {
        refreshHelperRegistration()
        helperPollingTask?.cancel()
        generation += 1
        scheduleReadingExpiry()
        restartMonitoring(resetReader: resetReader)
        restartHelperPolling()
    }

    private func restartHelperPolling() {
        guard started, !isSuspended, sleepRestoreTask == nil else { return }
        // 展开菜单等界面变化可以等待本轮结果。再次查询会被 XPC 拒绝，还会使原回复失效。
        guard pollingStatusGeneration != generation else { return }
        helperPollingTask?.cancel()
        nextStatusUptime = nil
        let expectedGeneration = generation
        // 状态与新温度不能等候慢速 RPM 监控；风扇服务独立维持控制。
        helperPollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.isSuspended, self.generation == expectedGeneration else { return }
                let started = ProcessInfo.processInfo.systemUptime
                let hadGap = self.helperStatusGapStarted != nil
                self.nextStatusUptime = nil
                if self.helperRegistered && !self.helperInstalling {
                    self.pollingStatusGeneration = expectedGeneration
                    await self.refreshHelperSession()
                    guard !Task.isCancelled, self.generation == expectedGeneration else { return }
                    self.pollingStatusGeneration = nil
                }
                // 后台系统自动状态不轮询；打开窗口/菜单、切换策略或连接失效时再唤醒。
                guard (!self.managedFanStatus && (self.detailedMonitoring || self.menuPresented)) || self.hasCustomControl || self.recoveryUnconfirmed
                        || (self.helperRegistered && (self.startupRestorePending || self.helperStatusPending)) || self.helperInstalling else { return }
                // 仅在状态缺口刚出现时快速复查一次，持续阻塞仍按常规节奏轮询。
                let firstGap = !hadGap && self.helperStatusGapStarted != nil
                let uptime = ProcessInfo.processInfo.systemUptime
                let delay = firstGap ? 0.25 : self.statusCadence.delay(after: uptime - started)
                self.nextStatusUptime = uptime + delay
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    func setDetailedMonitoring(_ visible: Bool) {
        guard detailedMonitoring != visible else { return }
        detailedMonitoring = visible
        if visible { refreshHelperRegistration() }
        restartMonitoring()
        restartHelperPolling()
    }

    func setMenuPresented(_ presented: Bool) {
        guard menuPresented != presented else { return }
        menuPresented = presented
        if presented { refreshHelperRegistration() }
        restartMonitoring()
        restartHelperPolling()
    }

    private var needsMonitoring: Bool {
        detailedMonitoring || menuPresented || settings.menuDisplay != .none || settings.animateMenuIcon || needsResumeReadings
    }

    private var needsMenuTemperature: Bool {
        menuPresented || settings.menuDisplay == .temperature || settings.menuDisplay == .both
    }

    private var statusCadence: FanSamplingCadence {
        if recoveryUnconfirmed || helperStatusPending { return .control }
        guard hasCustomControl else { return .monitoring }
        guard managedFanStatus, helperAvailable, !displayPolicies.isEmpty, fanSafetyMessage == nil else { return .control }
        // 后台仅在菜单栏能复用服务温度时跟随显示周期。转速和动画由本地监控独立更新。
        if detailedMonitoring || menuPresented { return .monitoring }
        if needsMenuTemperature, let id = selectedSensor?.id,
           policies.contains(where: { $0.mode == .sensor && $0.sensorID == id }) { return .monitoring }
        return .background
    }

    private var hasSavedFanControl: Bool { lastControl?.policies.contains { $0.mode != .automatic } == true }
    private var needsResumeReadings: Bool { recoveryUnconfirmed || (startupRestorePending && hasSavedFanControl) }

    private func restartMonitoring(resetReader: Bool = false) {
        guard started, !isSuspended, sleepRestoreTask == nil else { return }
        pollingTask?.cancel()
        monitoringGeneration += 1
        let expectedGeneration = generation, expectedMonitoring = monitoringGeneration
        guard needsMonitoring || snapshot == nil else { pollingTask = nil; return }
        pollingTask = Task { [weak self] in
            if resetReader { await self?.reader.reset() }
            if self?.detailedMonitoring == true { await self?.reader.refreshTemperatureCatalog() }
            while !Task.isCancelled {
                guard let self, !self.isSuspended, self.generation == expectedGeneration,
                      self.monitoringGeneration == expectedMonitoring else { return }
                let started = ProcessInfo.processInfo.systemUptime
                let full = self.detailedMonitoring || self.snapshot == nil || self.needsResumeReadings
                do {
                    var value: HardwareSnapshot
                    if full {
                        value = try await self.reader.sample()
                        value = self.mergeServiceReadings(value, at: Date())
                    } else {
                        let sensor = self.selectedSensor ?? self.snapshot?.sensors.first(where: { self.settings.sensorID.isEmpty ? $0.group == .cpu : $0.id == self.settings.sensorID })
                        let sources: [ControlTemperatureSource]
                        if self.needsMenuTemperature, let snapshot = self.snapshot, let sensor {
                            sources = (try? ControlTemperatureSource.resolve([FanPolicy(fanID: "", mode: .sensor, sensorID: sensor.id)], in: snapshot)) ?? []
                        } else { sources = [] }
                        let extraSources = sources.filter { !self.canReuseTemperature($0.id) }
                        value = try await self.hasCustomControl ? self.reader.sampleTelemetry(temperatureSources: extraSources)
                            : self.reader.sample(temperatureSources: extraSources)
                        value = self.mergeMonitoringReadings(value)
                    }
                    guard !Task.isCancelled, self.generation == expectedGeneration,
                          self.monitoringGeneration == expectedMonitoring else { return }
                    self.snapshot = value
                    self.now = Date()
                    self.connectionError = nil
                    self.isLoading = false
                } catch {
                    guard !Task.isCancelled, self.generation == expectedGeneration,
                          self.monitoringGeneration == expectedMonitoring else { return }
                    if self.connectionError != error.localizedDescription { self.record(error.localizedDescription, error: true) }
                    self.connectionError = error.localizedDescription
                    self.isLoading = false
                }
                guard self.needsMonitoring else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                try? await Task.sleep(for: .seconds(self.connectionError == nil ? FanSamplingCadence.monitoring.delay(after: elapsed) : 5))
            }
        }
    }

    /// 服务读数应能维持到下次查询，并给响应留出时间。 / Reuse service readings only if they cover the next query and its response.
    private func canReuseTemperature(_ id: String) -> Bool {
        guard !helperStatusPending, let shared = serviceControlSnapshot,
              shared.model == snapshot?.model, shared.source == snapshot?.source,
              let sensor = shared.sensors.first(where: { $0.id == id }) else { return false }
        let date = Date()
        let wait = nextStatusUptime.map { max(0, $0 - ProcessInfo.processInfo.systemUptime) } ?? statusCadence.rawValue
        return sensor.isFresh(at: date) && sensor.isFresh(at: date.addingTimeInterval(wait + 0.2))
    }

    /// 到期只更新界面时间，不查询服务或读取硬件。 / Expire displayed readings without querying the service or hardware.
    private func scheduleReadingExpiry() {
        readingExpiryTask?.cancel()
        guard started, !isSuspended, let snapshot else { return }
        let date = Date()
        if snapshot.fans.contains(where: { $0.isFresh(at: now) != $0.isFresh(at: date) })
            || snapshot.sensors.contains(where: { $0.isFresh(at: now) != $0.isFresh(at: date) }) { now = date }
        let fanDates = snapshot.fans.compactMap { $0.isFresh(at: date) ? $0.sampledAt : nil }
        let sensorDates = snapshot.sensors.compactMap { $0.isFresh(at: date) ? $0.sampledAt : nil }
        guard let oldest = (fanDates + sensorDates).min() else { return }
        let remaining = HardwareSnapshot.readingLifetime - date.timeIntervalSince(oldest)
        readingExpiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(remaining + 0.01)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.scheduleReadingExpiry()
        }
    }

    private func mergeMonitoringReadings(_ reading: HardwareSnapshot) -> HardwareSnapshot {
        var value = reading
        // 名称始终沿用库返回的目录；未采样的测点保持旧时间，不能伪装成新读数。
        let updates = Dictionary(value.sensors.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        value.sensors = (snapshot?.sensors ?? []).map { previous in
            guard var update = updates[previous.id] else { return previous }
            update.name = previous.name
            return update
        }
        for index in value.fans.indices {
            if let previous = snapshot?.fans.first(where: { $0.id == value.fans[index].id }) { value.fans[index].name = previous.name }
        }
        return mergeServiceReadings(value, at: Date())
    }

    /// 仅合并同一设备更新的有效反馈，保留原采样时间和监控目录。 / Merge newer valid feedback without changing sample times or the monitoring catalog.
    private func mergeServiceReadings(_ reading: HardwareSnapshot, at date: Date) -> HardwareSnapshot {
        guard let shared = serviceControlSnapshot, shared.model == reading.model, shared.source == reading.source else { return reading }
        var value = reading
        let sensors = Dictionary(shared.sensors.filter { $0.isFresh(at: date) }.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        for index in value.sensors.indices {
            let current = value.sensors[index]
            guard var update = sensors[current.id] else { continue }
            if current.isFresh(at: date), let previous = current.sampledAt, let incoming = update.sampledAt, previous > incoming { continue }
            update.name = current.name; update.group = current.group
            value.sensors[index] = update
        }
        for index in value.fans.indices {
            let current = value.fans[index]
            guard let update = shared.fans.first(where: { $0.id == current.id }), update.isControlFresh(at: date) else { continue }
            if current.isControlFresh(at: date), let previous = current.controlSampledAt ?? current.sampledAt,
               let incoming = update.controlSampledAt ?? update.sampledAt, previous > incoming { continue }
            value.fans[index].mode = update.mode
            value.fans[index].target = update.target
            value.fans[index].controlSampledAt = update.controlSampledAt ?? update.sampledAt
        }
        return value
    }

    func retry() {
        isLoading = true
        guard !isSuspended else { return }
        started = true
        beginPolling(resetReader: true)
    }

    func suspend() {
        guard !isSuspended else { return }
        isSuspended = true
        readingExpiryTask?.cancel()
        sleepModeRevision += 1
        sleepControl.stop()
        Task { try? await sleepControl.release() }
        helperStatusPending = false
        if !managedFanSleep { helperSessionKnown = false }
        startupRestorePending = false
        pollingTask?.cancel(); helperPollingTask?.cancel(); generation += 1
        if !managedFanSleep && (hasCustomControl || controlPending || recoveryUnconfirmed) {
            recoveryUnconfirmed = true
            if sleepRestoreTask == nil {
                sleepRestoreTask = Task { do { try await restoreHardware() } catch { record(error.localizedDescription, error: true) } }
            }
        } else if !managedFanSleep {
            policies = []; activePresetID = nil; activeBuiltIn = "automatic"
        }
        record(text("系统睡眠，暂停采样。", "System sleeping. Sampling paused."))
    }

    func resume() {
        guard isSuspended else { return }
        isSuspended = false
        sleepControl.start()
        snapshot = nil
        if managedFanSleep {
            helperAvailable = false
            helperStatusPending = true
            record(text("系统已唤醒，正在刷新监控。", "System awake. Refreshing monitoring."))
            retry()
            return
        }
        startupRestorePending = true
        startupRestoreAttempts = 0
        lastRestoreSample = nil
        record(text("系统已唤醒，等待最新读数后恢复上次策略。", "System awake. Waiting for fresh readings to resume the last policy."))
        let expectedGeneration = generation
        Task {
            // 快速唤醒时，睡眠前的恢复请求可能仍在进行；先完成交接，避免随后清除新策略。
            await sleepRestoreTask?.value
            guard generation == expectedGeneration, !isSuspended else { return }
            sleepRestoreTask = nil
            retry()
        }
    }

    func stop() {
        readingExpiryTask?.cancel()
        pollingTask?.cancel(); helperPollingTask?.cancel(); generation += 1
        started = false
        startupRestorePending = false
        sleepModeRevision += 1
        do { try releaseIdleSleepAssertion() }
        catch { record(error.localizedDescription, error: true) }
        sleepControl.stop()
        if helper !== sleepHelper { sleepHelper.disconnect() }
        helper.disconnect()
        endClamshellActivity()
    }

    private func updateClamshellActivity() {
        guard sleepControl.needsRelease, !isSuspended else { endClamshellActivity(); return }
        if clamshellActivity == nil {
            clamshellActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                     reason: "维持合盖防休眠会话心跳")
        }
    }

    private func endClamshellActivity() {
        if let clamshellActivity { ProcessInfo.processInfo.endActivity(clamshellActivity) }
        clamshellActivity = nil
    }

    func apply(_ newPolicies: [FanPolicy], presetID: UUID? = nil, builtIn: String = "custom", isRecovery: Bool = false) async throws {
        guard canControl, var snapshot else { throw ControlError.readOnly }
        controlPending = true
        defer { controlPending = false }
        let expectedGeneration = generation, expectedUserControlEpoch = userControlEpoch
        let temperatureSources = try ControlTemperatureSource.resolve(newPolicies, in: snapshot)
        let date = Date()
        let needsFreshFans = newPolicies.contains { policy in
            policy.mode != .automatic && snapshot.fans.first(where: { $0.id == policy.fanID })?.isFresh(at: date) != true
        }
        let needsFreshSensors = temperatureSources.contains { source in snapshot.sensors.first(where: { $0.id == source.id })?.isFresh(at: date) != true }
        if !detailedMonitoring && (needsFreshFans || needsFreshSensors) {
            // 后台按用户操作补读所选策略需要的数据，不恢复完整持续采样。
            let reading = try await sampleForControl(temperatureSources)
            guard generation == expectedGeneration, userControlEpoch == expectedUserControlEpoch,
                  !isSuspended, helperAvailable, !recoveryUnconfirmed else { throw ControlError.readOnly }
            snapshot = mergeMonitoringReadings(reading)
            self.snapshot = snapshot
            now = Date()
        }
        try PolicyValidator.validate(newPolicies, in: snapshot, at: Date())
        startupRestorePending = false
        controlRevision += 1
        let expectedRevision = controlRevision
        let expected = newPolicies.contains(where: { $0.mode != .automatic }) ? newPolicies : []
        do {
            let reply = try await helper.request(HelperRequest(operation: .apply, policies: newPolicies,
                                                             temperatureSources: temperatureSources))
            guard controlRevision == expectedRevision, userControlEpoch == expectedUserControlEpoch else { throw HelperClientError.disconnected }
            if reply.fanCommand?.outcome == .deferred, reply.ownsIntent == true,
               let status = reply.status, status.desiredPolicies == newPolicies {
                policies = newPolicies
                displayPolicies = status.policies
                if !reply.ownsSession { activePresetID = nil; activeBuiltIn = "automatic" }
                helperSessionKnown = true
                helperAvailable = reply.available && !status.recoveryBlocked
                recoveryUnconfirmed = status.recoveryBlocked
                helperMessage = status.message ?? helperStatusSyncMessage
                lastControl = LastControlConfiguration(model: snapshot.model, policies: newPolicies,
                                                       presetID: presetID, fullSpeed: builtIn == "full")
                saveLastControl()
                return
            }
            guard reply.status?.recoveryBlocked == false, reply.status?.policies == expected else { throw SessionError.recoveryRequired }
        } catch {
            guard controlRevision == expectedRevision, userControlEpoch == expectedUserControlEpoch else { throw error }
            if let error = error as? HelperClientError, case .readingsNotReady = error { throw error }
            if let error = error as? HelperClientError {
                let requested = LastControlConfiguration(model: snapshot.model, policies: newPolicies,
                                                         presetID: presetID, fullSpeed: builtIn == "full")
                switch error {
                case .fanCommandUnconfirmed(let sequence):
                    if managedFanStatus { awaitingFanCommand = (sequence, requested) }
                    else { uncertainApply = requested }
                case .timeout: uncertainApply = requested
                default: break
                }
                if awaitingFanCommand != nil || uncertainApply != nil {
                    recoveryUnconfirmed = true
                    helperAvailable = false
                    throw error
                }
            }
            if let error = error as? HelperClientError, error.requiresSamplingRecovery {
                if !managedFanStatus && controlRevision == expectedRevision && !isRecovery {
                    lastControl = LastControlConfiguration(model: snapshot.model, policies: newPolicies,
                                                           presetID: presetID, fullSpeed: builtIn == "full")
                    saveLastControl()
                    startupRestoreAttempts = 0; lastRestoreSample = nil
                    startupRestorePending = true
                }
                if !managedFanStatus {
                    staleWriteRetry = true
                    nextStaleWriteRetry = ProcessInfo.processInfo.systemUptime + 1
                }
                recoveryUnconfirmed = true
                throw error
            }
            // 服务已回复时保留连接，让状态查询确认旧策略或服务端恢复结果。
            switch error as? HelperClientError {
            case .remote?: break
            default: helper.disconnect()
            }
            recoveryUnconfirmed = true
            helperAvailable = false
            throw error
        }
        guard controlRevision == expectedRevision else { throw HelperClientError.disconnected }
        staleWriteRetry = false
        policies = newPolicies
        displayPolicies = expected
        fanSafetyMessage = nil
        helperSessionKnown = true
        activePresetID = presetID; activeBuiltIn = builtIn
        syncActivePreset()
        rememberControl()
        record(text("策略已应用：", "Policy applied: ") + activePresetName)
    }

    /// 超时只释放界面等待；旧读取结束前禁止排入新读取。 / Release the UI on timeout and do not queue another read until the old one finishes.
    private func sampleForControl(_ sources: [ControlTemperatureSource]) async throws -> HardwareSnapshot {
        guard pendingControlSample == nil else { throw ControlSamplingError.pending }
        let id = UUID()
        pendingControlSample = id
        let reader = self.reader
        let sample = Task.detached { try await reader.sample(temperatureSources: sources) }
        return try await withCheckedThrowingContinuation { continuation in
            let reply = ControlSampleReply(continuation)
            reply.timeout = Task {
                do { try await Task.sleep(for: controlSampleTimeout) } catch { return }
                reply.finish(.failure(ControlSamplingError.timeout))
            }
            Task { [weak self] in
                let result = await sample.result
                if self?.pendingControlSample == id { self?.pendingControlSample = nil }
                reply.finish(result)
            }
        }
    }

    func applyFan(_ policy: FanPolicy) async throws {
        var updated = policies.filter { $0.fanID != policy.fanID }
        updated.append(policy)
        try await apply(updated)
    }

    func presentControlUnavailable() {
        if helperStatusPending { alertMessage = helperStatusSyncMessage }
        else { showControlSetup = true }
    }

    func applyPreset(_ preset: FanPreset) {
        guard canControl else { presentControlUnavailable(); return }
        Task {
            do {
                guard preset.source == .live, preset.model == snapshot?.model else { throw ControlError.wrongDevice }
                try await apply(preset.policies, presetID: preset.id)
            } catch { alertMessage = error.localizedDescription; record(error.localizedDescription, error: true) }
        }
    }

    func applyFullSpeed() async throws {
        guard let snapshot, !snapshot.fans.isEmpty else { throw ControlError.missingFan }
        let controllable = snapshot.fans.filter(\.controlSupported)
        guard !controllable.isEmpty else { throw ControlError.unsupportedFan }
        let full = try controllable.map { fan -> FanPolicy in
            guard let range = fan.validRange else { throw ControlError.invalidRange }
            return FanPolicy(fanID: fan.id, mode: .fixed, rpm: range.upperBound)
        }
        try await apply(full, builtIn: "full")
    }

    func restoreAutomatic() {
        guard helperAvailable || helperStatusPending || hasCustomControl || recoveryUnconfirmed || controlPending else { presentControlUnavailable(); return }
        if !controlPending && !hasCustomControl && !recoveryUnconfirmed && snapshot?.fans.contains(where: { $0.mode == .fixed }) == true {
            alertMessage = text("请先在其他风扇工具中恢复自动并退出该工具，再使用 Fan Control 调速。", "Restore automatic mode in the other fan utility and quit it before using Fan Control.")
            return
        }
        startupRestorePending = false
        staleWriteRetry = false
        userControlEpoch += 1
        controlRevision += 1
        pendingAutomaticIntent = true
        if let snapshot {
            lastControl = LastControlConfiguration(model: snapshot.model, policies: [], presetID: nil, fullSpeed: false)
            saveLastControl()
        }
        uncertainApply = nil
        awaitingFanCommand = nil
        Task {
            defer { pendingAutomaticIntent = false }
            do { try await restoreHardware(rememberSelection: true, interruptPending: true) } catch { alertMessage = error.localizedDescription }
        }
    }

    func savePreset(name: String, customPolicies: [FanPolicy]? = nil) throws {
        guard let snapshot else { throw ControlError.missingFan }
        let name = try PresetRepository.validatedName(name)
        try PresetRepository.checkUnique(name, in: currentPresets)
        let values = try snapshot.fans.map { fan in
            if let policy = (customPolicies ?? displayPolicies).first(where: { $0.fanID == fan.id }) { return policy }
            guard let mode = fan.mode else { throw ControlError.invalidConfiguration }
            // 保存本机实际观测的配置，不能把外部手动控制误记为系统自动。
            return FanPolicy(fanID: fan.id, mode: mode, rpm: mode == .fixed ? fan.target : nil)
        }
        guard !values.isEmpty else { throw ControlError.missingFan }
        try PolicyValidator.validate(values, in: snapshot, at: Date())
        let preset = FanPreset(name: name, model: snapshot.model, source: .live, policies: values)
        let updated = presets + [preset]
        try repository.save(updated)
        presets = updated
        if customPolicies == nil && hasCustomControl { activePresetID = preset.id; rememberControl() }
        record(text("已保存预设：", "Preset saved: ") + name)
    }

    func renamePreset(_ preset: FanPreset, name: String) throws {
        let name = try PresetRepository.validatedName(name)
        try PresetRepository.checkUnique(name, in: currentPresets, excluding: preset.id)
        var updated = presets
        guard let index = updated.firstIndex(where: { $0.id == preset.id }) else { return }
        updated[index].name = name
        try repository.save(updated); presets = updated
    }

    func deletePreset(_ preset: FanPreset) {
        perform {
            let updated = presets.filter { $0.id != preset.id }
            try repository.save(updated); presets = updated
            if activePresetID == preset.id { activePresetID = nil; activeBuiltIn = "custom" }
            if lastControl?.presetID == preset.id {
                lastControl?.presetID = nil
                saveLastControl()
            }
        }
    }

    func refreshLoginStatus() {
        loginEnabled = SMAppService.mainApp.status == .enabled
        loginNeedsApproval = SMAppService.mainApp.status == .requiresApproval
    }

    func refreshHelperRegistration() {
        helperRegistered = helper.installed
        if !helper.bundled { helperMessage = text("当前构建未包含控制服务", "This build does not include the control service") }
        else if !helper.signed { helperMessage = text("控制服务签名无效，请重新构建应用", "The control service signature is invalid. Rebuild the app.") }
        else if let snapshot, snapshot.fanCountKnown, snapshot.fans.isEmpty { helperMessage = text("此设备没有风扇，仅提供温度监控。", "This device has no fans. Temperature monitoring is available.") }
        else if let snapshot, !snapshot.fans.contains(where: { $0.controlSupported }) { helperMessage = text("未检测到可用的调速接口或有效转速范围，目前仅支持监控。", "No compatible fan control interface or valid speed range was detected. Monitoring is available.") }
        else if !helperRegistered { helperMessage = text("启用控制服务后，即可切换预设和调节风扇。", "Enable the control service to switch presets and adjust fan speeds.") }
        else if helperMessage.isEmpty { helperMessage = text("控制服务已安装，正在连接…", "Control service installed. Connecting…") }
        if !helperRegistered { helperAvailable = false; helperStatusPending = false; helperConnectionFailed = false }
    }

    func registerHelper(automatic: Bool = false) {
        guard !helperInstalling else { return }
        if helperRegistered, let identity = helperBuildIdentity {
            defaults.set(identity, forKey: "automaticHelperRepairAttemptedBuild")
        }
        helperStatusCheck += 1
        helperInstalling = true
        if automatic {
            helperMessage = text("控制服务连接失效，正在更新；请完成管理员授权。", "The control service connection is outdated. Updating; please complete administrator approval.")
        }
        Task {
            defer { helperInstalling = false }
            do {
                try await sleepControl.release()
                sleepControl.stop()
                defer { sleepControl.start() }
                try await helper.register()
                refreshHelperRegistration()
                await refreshHelperSession()
            } catch {
                helperMessage = error.localizedDescription
                if !automatic { alertMessage = error.localizedDescription }
            }
        }
    }

    func removeHelper() {
        guard !helperInstalling else { return }
        helperStatusCheck += 1
        helperInstalling = true
        Task {
            defer { helperInstalling = false }
            do {
                try await sleepControl.release()
                sleepControl.stop()
                defer { sleepControl.start() }
                if hasCustomControl || recoveryUnconfirmed { try await restoreHardware() }
                try await helper.unregister(connectionFailed: helperConnectionFailed)
                lastControl = nil
                defaults.removeObject(forKey: "lastControlConfiguration")
                startupRestorePending = false
                displayPolicies = []; policies = []; activePresetID = nil; activeBuiltIn = "automatic"
                refreshHelperRegistration()
            } catch { helperMessage = error.localizedDescription; alertMessage = error.localizedDescription }
        }
    }

    private func safetyNotice(for status: SessionStatus) -> String? {
        if status.recoveryBlocked { return text("恢复系统自动尚未确认。", "Automatic mode has not been confirmed.") }
        if status.owner == nil && status.intentOwner != nil {
            return text("暂由系统控制。读数恢复后，服务会重新验证预设。", "The system is in control. The service will recheck the preset when readings recover.")
        }
        switch status.recoveryReason {
        case .thermalEmergency:
            return text("系统热压力过高，已交还系统。冷却后可重新选择预设。", "Thermal pressure was too high. The system is in control. Select a preset again after cooling.")
        case .controlFailure:
            if status.message == SessionError.externallyControlled.localizedDescription {
                return text("风扇控制权已改变，已停止调速。", "Fan control changed externally. The preset has stopped.")
            }
            return english ? "Fan control stopped. Check Connection & diagnostics for details." : status.message
        default: return status.owner == nil ? nil : status.message
        }
    }

    private func refreshHelperSession() async {
        guard !controlPending else { return }
        helperStatusCheck += 1
        let check = helperStatusCheck
        let revision = controlRevision, expectedGeneration = generation
        do {
            let reply = try await helper.request(HelperRequest(operation: .status))
            guard !controlPending, check == helperStatusCheck, revision == controlRevision, expectedGeneration == generation else { return }
            guard let status = reply.status else { throw SessionError.recoveryRequired }
            managedFanStatus = reply.fanStatusManaged == true
            managedFanSleep = reply.fanSleepManaged == true
            helperConnectedThisLaunch = true
            if let start = helperStatusGapStarted {
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                sleepLog.event("fan", "status.resumed", "elapsed=\(elapsed) owns=\(reply.ownsSession) blocked=\(status.recoveryBlocked)")
            }
            helperStatusPending = false
            helperSessionKnown = true
            helperConnectionFailed = false
            if let awaiting = awaitingFanCommand {
                guard let completed = reply.fanCommand, completed.sequence >= awaiting.sequence else { return }
                awaitingFanCommand = nil
                recoveryUnconfirmed = status.recoveryBlocked
                if completed.sequence == awaiting.sequence, let configuration = awaiting.configuration,
                   completed.outcome == .applied || completed.outcome == .deferred,
                   (reply.ownsIntent == true && status.desiredPolicies == configuration.policies)
                    || (reply.ownsSession && status.policies == configuration.policies),
                   lastControl != configuration {
                    lastControl = configuration
                    saveLastControl()
                }
            }
            serviceControlSnapshot = reply.controlSnapshot
            if let current = snapshot {
                let date = Date()
                let updated = mergeServiceReadings(current, at: date)
                if current.sensors != updated.sensors || current.fans != updated.fans {
                    snapshot = updated
                    now = date
                }
            }
            if reply.ownsIntent == true, let desired = status.desiredPolicies {
                uncertainApply = nil
                startupRestorePending = false
                staleWriteRetry = false
                recoveryUnconfirmed = status.recoveryBlocked
                helperAvailable = reply.available && !status.recoveryBlocked
                if policies != desired { policies = desired }
                if displayPolicies != status.policies { displayPolicies = status.policies }
                helperMessage = status.message ?? text("控制服务独立维持策略", "The service is maintaining the policy")
                let notice = safetyNotice(for: status)
                if fanSafetyMessage != notice, let message = status.message { record(message) }
                fanSafetyMessage = notice
                if !reply.ownsSession { activePresetID = nil; activeBuiltIn = "automatic" }
                if reply.ownsSession && status.policies == desired {
                    if let lastControl, lastControl.policies == desired {
                        activePresetID = lastControl.presetID
                        activeBuiltIn = lastControl.fullSpeed ? "full" : "custom"
                    }
                    syncActivePreset(); rememberControl()
                } else if let snapshot, lastControl?.policies != desired {
                    lastControl = LastControlConfiguration(model: snapshot.model, policies: desired,
                        presetID: activePresetID, fullSpeed: activeBuiltIn == "full")
                    saveLastControl()
                }
                return
            }
            if let uncertain = uncertainApply, !status.recoveryBlocked {
                if reply.ownsSession && status.policies == uncertain.policies {
                    policies = uncertain.policies
                    displayPolicies = uncertain.policies
                    activePresetID = uncertain.presetID
                    activeBuiltIn = uncertain.fullSpeed ? "full" : "custom"
                    recoveryUnconfirmed = false
                    uncertainApply = nil
                } else if status.owner == nil {
                    uncertainApply = nil
                    recoveryUnconfirmed = false
                    if !managedFanStatus && !pendingAutomaticIntent && (status.recoveryReason == nil || status.recoveryReason?.permitsAutomaticResume == true) {
                        lastControl = uncertain
                        saveLastControl()
                        startupRestoreAttempts = 0
                        lastRestoreSample = nil
                        startupRestorePending = true
                        staleWriteRetry = true
                        nextStaleWriteRetry = ProcessInfo.processInfo.systemUptime + 1
                    }
                }
            }
            recoveryUnconfirmed = status.recoveryBlocked || (recoveryUnconfirmed && status.owner != nil && !reply.ownsSession)
            helperAvailable = reply.available && !recoveryUnconfirmed
            helperMessage = reply.available ? text("控制服务已连接", "Control service connected") : (status.message ?? text("控制暂不可用：未检测到可用的调速接口，或另一连接正在使用服务。", "Control unavailable: no compatible fan control interface or another active connection."))
            let safetyMessage = reply.ownsSession || (status.owner == nil && status.intentOwner == nil)
                ? safetyNotice(for: status) : nil
            if fanSafetyMessage != safetyMessage, let safetyMessage { record(status.message ?? safetyMessage) }
            fanSafetyMessage = safetyMessage
            if let safetyMessage { helperMessage = safetyMessage }
            if displayPolicies != status.policies { displayPolicies = status.policies }
            if !recoveryUnconfirmed {
                // 服务确认安全故障时终止恢复；Never retry a confirmed safety failure.
                if startupRestorePending && (status.recoveryReason == .serviceRestarted ||
                   (startupRestoreAttempts > 0 && (status.recoveryReason == .controlFailure || status.recoveryReason == .thermalEmergency))) {
                    startupRestorePending = false
                    let message = text("上次策略未自动恢复：", "Last policy was not resumed: ")
                        + (status.message ?? SessionError.recoveryRequired.localizedDescription)
                    alertMessage = message
                    record(message, error: true)
                }
                let wasControlling = hasCustomControl
                if !managedFanStatus, !pendingAutomaticIntent, wasControlling, !reply.ownsSession, status.owner == nil,
                   status.recoveryReason?.permitsAutomaticResume == true {
                    startupRestorePending = true
                    startupRestoreAttempts = 0
                    lastRestoreSample = nil
                    staleWriteRetry = status.recoveryReason == .postWriteStale || status.recoveryReason == .samplingInterrupted
                    nextStaleWriteRetry = ProcessInfo.processInfo.systemUptime + (staleWriteRetry ? 1 : 0)
                }
                let ownedPolicies = reply.ownsSession ? status.policies : []
                if policies != ownedPolicies { policies = ownedPolicies }
                syncActivePreset()
                if wasControlling && !reply.ownsSession, let message = status.message { record(message) }
                if reply.ownsSession {
                    startupRestorePending = false
                    rememberControl()
                } else if status.owner != nil {
                    // 另一连接拥有会话时沿用服务返回的策略，仅同步界面。
                    startupRestorePending = false
                    if lastControl == nil { rememberControl() }
                } else {
                    await restoreLastControlIfNeeded()
                }
            } else {
                activePresetID = nil; activeBuiltIn = "automatic"
            }
        } catch {
            guard !controlPending, check == helperStatusCheck, revision == controlRevision, expectedGeneration == generation else { return }
            if let clientError = error as? HelperClientError, clientError.isUnconfirmedStatus {
                helperAvailable = false
                helperStatusPending = true
                let uptime = ProcessInfo.processInfo.systemUptime
                if helperStatusGapStarted == nil {
                    helperStatusGapStarted = uptime
                    sleepLog.event("fan", "status.waiting", "active=\(hasCustomControl) \(clientError.localizedDescription)")
                }
                helperStatusDelayed = uptime - (helperStatusGapStarted ?? uptime) >= 6
                if !helperSessionKnown { helperMessage = helperStatusSyncMessage }
                else if helperStatusDelayed { helperMessage = text("控制状态暂未更新。", "Control status has not updated.") }
                return
            }
            helperAvailable = false
            helperStatusPending = false
            helperSessionKnown = false
            if let clientError = error as? HelperClientError, case .remote(let detail) = clientError {
                helperConnectedThisLaunch = true
                helperConnectionFailed = false
                helperMessage = detail
                if hasCustomControl { recoveryUnconfirmed = true }
                return
            }
            helperConnectionFailed = true
            helperMessage = text("控制服务无法连接。请在设置中更新服务。", "Unable to connect to the control service. Update it in Settings.") + " " + error.localizedDescription
            if hasCustomControl { recoveryUnconfirmed = true }
            automaticallyRepairHelper(after: error)
        }
    }

    private var helperBuildIdentity: String? {
        let app = Bundle.main.bundleURL
        let bundledHelper = app.appendingPathComponent("Contents/Library/HelperTools/FanControlHelper")
        guard let client = try? CodeIdentity.read(at: app, identifier: HelperConstants.appIdentifier),
              let service = try? CodeIdentity.read(at: bundledHelper, identifier: HelperConstants.machService) else { return nil }
        return client.hash + ":" + service.hash
    }

    private func automaticallyRepairHelper(after error: any Error) {
        guard !helperConnectedThisLaunch, helperRegistered, !helperInstalling,
              !hasCustomControl, !recoveryUnconfirmed, !sleepControl.needsRelease, canRegisterHelper,
              let identity = helperBuildIdentity,
              defaults.string(forKey: "automaticHelperRepairAttemptedBuild") != identity else { return }
        if let clientError = error as? HelperClientError {
            switch clientError {
            case .timeout, .fanCommandUnconfirmed, .stateUnavailable, .invalidResponse, .remote, .readingsNotReady, .confirmedWriteStale, .controlSampleExpired: return
            case .disconnected, .protocolMismatch: break
            }
        }
        registerHelper(automatic: true)
    }

    func restoreHardware(rememberSelection: Bool = false, interruptPending: Bool = false) async throws {
        // 退出或睡眠可能发生在一次 apply 中间；先让该请求结束，再恢复。
        while controlPending && !interruptPending { try await Task.sleep(for: .milliseconds(100)) }
        controlPending = true
        controlRevision += 1
        defer { controlPending = false }
        do {
            let reply = try await helper.request(HelperRequest(operation: .restore))
            guard reply.status?.recoveryBlocked == false else { throw SessionError.recoveryRequired }
            policies = []; activePresetID = nil; activeBuiltIn = "automatic"; recoveryUnconfirmed = false
            fanSafetyMessage = nil
            displayPolicies = []; helperSessionKnown = true
            if rememberSelection { rememberControl() }
            record(text("已确认恢复系统自动。", "Restored to automatic mode."))
        } catch {
            switch error as? HelperClientError {
            case .fanCommandUnconfirmed(let sequence)?:
                if managedFanStatus { awaitingFanCommand = (sequence, nil) }
            case .timeout?, .remote?: break
            default: helper.disconnect()
            }
            recoveryUnconfirmed = true
            throw error
        }
    }

    func setSleepMode(_ mode: SleepPreventionMode) async {
        guard !isSuspended, !sleepModeChanging, !sleepControl.pending else { return }
        guard mode != sleepMode || sleepControl.phase == .unknown else { return }
        guard !helperInstalling || (mode != .includingClosedLid && !sleepControl.needsRelease) else { return }
        let previousMode = sleepMode
        let revision = sleepModeRevision
        sleepModeChanging = true
        defer { sleepModeChanging = false }
        sleepActionError = nil
        do {
            switch mode {
            case .off:
                try releaseIdleSleepAssertion()
                try await sleepControl.release()
            case .keepAwake:
                try await sleepControl.release()
                guard revision == sleepModeRevision else { return }
                idleSleepAssertionID = try idleSleepAssertion.acquire()
            case .includingClosedLid:
                if !sleepHelper.installed || helperConnectionFailed {
                    guard canRegisterHelper else { throw ControlError.readOnly }
                    helperInstalling = true
                    defer { helperInstalling = false }
                    try await helper.register()
                    guard revision == sleepModeRevision else { return }
                    refreshHelperRegistration()
                }
                try releaseIdleSleepAssertion()
                try await sleepControl.setEnabled(true)
            }
        } catch {
            guard revision == sleepModeRevision else { return }
            var detail = error.localizedDescription
            // 合盖模式的失败已确认恢复时，可以保留用户原先的普通防休眠。
            if previousMode == .keepAwake, idleSleepAssertionID == nil, !sleepControl.needsRelease {
                do { idleSleepAssertionID = try idleSleepAssertion.acquire() }
                catch { detail += "\n" + error.localizedDescription }
            }
            record(detail, error: true)
            sleepActionError = detail
        }
    }

    private func releaseIdleSleepAssertion() throws {
        guard let id = idleSleepAssertionID else { return }
        try idleSleepAssertion.release(id)
        idleSleepAssertionID = nil
    }

    var sleepActionError: String?

    func restoreForTermination() async throws {
        sleepModeRevision += 1
        try await sleepControl.release()
        if hasCustomControl || recoveryUnconfirmed || controlPending { try await restoreHardware() }
    }

    func setLoginEnabled(_ enabled: Bool) {
        perform {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        }
        refreshLoginStatus()
    }

    private func syncActivePreset() {
        guard let snapshot else { return }
        let useLastSelection = activePresetID == nil && activeBuiltIn == "automatic"
        switch PresetSelection.resolve(policies: displayPolicies, in: snapshot, presets: selectablePresets,
                                       preferredID: activePresetID ?? (useLastSelection ? lastControl?.presetID : nil),
                                       preferFullSpeed: activeBuiltIn == "full" || (useLastSelection && lastControl?.fullSpeed == true)) {
        case .preset(let id): activePresetID = id; activeBuiltIn = "custom"
        case .automatic: activePresetID = nil; activeBuiltIn = "automatic"
        case .fullSpeed: activePresetID = nil; activeBuiltIn = "full"
        case .custom: activePresetID = nil; activeBuiltIn = "custom"
        }
    }

    private func rememberControl() {
        guard let snapshot else { return }
        let configuration = LastControlConfiguration(model: snapshot.model, policies: displayPolicies,
                                                       presetID: activePresetID, fullSpeed: activeBuiltIn == "full")
        guard lastControl != configuration else { return }
        lastControl = configuration
        saveLastControl()
    }

    private func saveLastControl() {
        guard let lastControl, let data = try? JSONEncoder().encode(lastControl) else { return }
        defaults.set(data, forKey: "lastControlConfiguration")
    }

    private func restoreLastControlIfNeeded() async {
        guard startupRestorePending, canControl, let snapshot else { return }
        if staleWriteRetry && ProcessInfo.processInfo.systemUptime < nextStaleWriteRetry { return }
        guard let lastControl, lastControl.policies.contains(where: { $0.mode != .automatic }) else {
            startupRestorePending = false
            return
        }
        // 高频状态轮询仍只校验每个样本一次，保留唤醒后的三个采样机会。
        guard lastRestoreSample != snapshot.timestamp else { return }
        lastRestoreSample = snapshot.timestamp
        do {
            try lastControl.validateForResume(in: snapshot, at: Date())
        } catch {
            startupRestoreAttempts += 1
            if staleWriteRetry { nextStaleWriteRetry = ProcessInfo.processInfo.systemUptime + min(30, pow(2, Double(min(startupRestoreAttempts - 1, 5)))) }
            if startupRestoreAttempts >= 3 && !staleWriteRetry {
                startupRestorePending = false
                let message = text("上次策略未自动恢复：", "Last policy was not resumed: ") + error.localizedDescription
                alertMessage = message
                record(message, error: true)
            }
            return
        }
        // 写入失败时停止，传输结果未知时先查询状态；Reconcile unknown transport outcomes before retrying.
        startupRestorePending = false
        let selection = PresetSelection.resolve(policies: lastControl.policies, in: snapshot, presets: selectablePresets,
                                                preferredID: lastControl.presetID, preferFullSpeed: lastControl.fullSpeed)
        let id: UUID? = if case .preset(let id) = selection { id } else { nil }
        let retryEpoch = userControlEpoch, retryGeneration = generation
        do {
            try await apply(lastControl.policies, presetID: id, builtIn: selection == .fullSpeed ? "full" : "custom", isRecovery: true)
            staleWriteRetry = false
            record(text("已恢复上次使用的策略。", "Resumed the last selected policy."))
        } catch {
            guard userControlEpoch == retryEpoch, generation == retryGeneration, !isSuspended else { return }
            if managedFanStatus { return }
            if let clientError = error as? HelperClientError {
                switch clientError {
                case .readingsNotReady, .timeout, .fanCommandUnconfirmed, .stateUnavailable, .disconnected, .confirmedWriteStale, .controlSampleExpired:
                    startupRestoreAttempts += 1
                    if staleWriteRetry { nextStaleWriteRetry = ProcessInfo.processInfo.systemUptime + min(30, pow(2, Double(min(startupRestoreAttempts - 1, 5)))) }
                    let safeToWait: Bool = if case .readingsNotReady = clientError { true }
                        else { clientError.requiresSamplingRecovery }
                    if startupRestoreAttempts < 3 || (staleWriteRetry && safeToWait) {
                        // 未确认的写入必须等状态查询解除恢复阻塞；Wait for confirmed recovery before retrying.
                        startupRestorePending = true
                        if case .readingsNotReady = clientError { return }
                        record(text("恢复请求未确认，等待控制服务确认系统自动后重试。", "Resume request unconfirmed. Waiting for confirmed automatic mode before retrying."))
                        return
                    }
                case .invalidResponse, .protocolMismatch, .remote: break
                }
            }
            let message = text("上次策略恢复失败：", "Unable to resume the last policy: ") + error.localizedDescription
            alertMessage = message
            record(message, error: true)
        }
    }

    func record(_ message: String, error: Bool = false) {
        sleepLog.event("app", "event", message, error: error)
        events.insert(DiagnosticEvent(message: message, isError: error), at: 0)
        if events.count > 100 { events.removeLast(events.count - 100) }
    }

    func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { alertMessage = error.localizedDescription; record(error.localizedDescription, error: true) }
    }

    var diagnosticReport: String {
        let readings = snapshot?.sensors.map { "\($0.id): \($0.celsius.map(String.init(describing:)) ?? "unavailable") °C" }.joined(separator: "\n") ?? "unavailable"
        let log = events.map { "\($0.date.ISO8601Format()) \($0.isError ? "ERROR" : "INFO") \($0.message)" }.joined(separator: "\n")
        return """
        Fan Control · \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown")
        OS: \(ProcessInfo.processInfo.operatingSystemVersionString)
        Model: \(snapshot == nil ? "unknown" : deviceName)
        Model identifier: \(snapshot?.model ?? "unknown")
        Source: AppleSMC
        Hardware control: \(helperAvailable ? "available" : "unavailable")
        Helper: \(helperMessage)
        Recovery unconfirmed: \(recoveryUnconfirmed)
        Helper protocol: \(HelperConstants.protocolVersion)
        Expected code identities: \(helperBuildIdentity ?? "unavailable")
        Fans: \(snapshot?.fans.count ?? 0)
        Sensors: \(snapshot?.sensors.count ?? 0)

        \(readings)

        \(log)
        """
    }

    func exportDiagnostics() {
        guard !diagnosticExportPending else { return }
        diagnosticExportPending = true
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "FanControl-diagnostics.txt"
        panel.allowedContentTypes = [.plainText]
        let started = ProcessInfo.processInfo.systemUptime
        sleepLog.event("app", "diagnostics.panel_opened", "sleepMode=\(sleepMode) sleepPhase=\(sleepControl.phase)")
        Task {
            defer { diagnosticExportPending = false }
            // 使用异步面板，选保存位置时继续维持合盖防休眠心跳。
            let response = await panel.begin()
            sleepLog.event("app", "diagnostics.panel_closed", "accepted=\(response == .OK) elapsed=\(ProcessInfo.processInfo.systemUptime - started)")
            guard response == .OK, let url = panel.url else { return }
            let sleepDetails = await sleepControl.diagnosticDetails()
            let report = diagnosticReport + "\n\n" + sleepDetails
            do {
                try report.write(to: url, atomically: true, encoding: .utf8)
                sleepLog.event("app", "diagnostics.exported", "bytes=\(report.utf8.count)")
            } catch {
                sleepLog.event("app", "diagnostics.export_failed", SleepDiagnosticLog.describe(error), error: true)
                perform { throw error }
            }
        }
    }
}
