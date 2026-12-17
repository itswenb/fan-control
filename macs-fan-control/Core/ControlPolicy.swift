import Foundation

public enum PolicyValidator {
    public static func validate(_ policies: [FanPolicy], in snapshot: HardwareSnapshot, at now: Date) throws {
        guard Set(policies.map(\.fanID)).count == policies.count else { throw ControlError.duplicateFan }
        for policy in policies {
            guard let fan = snapshot.fans.first(where: { $0.id == policy.fanID }) else { throw ControlError.missingFan }
            guard policy.mode != .automatic else { continue }
            guard fan.controlSupported else { throw ControlError.unsupportedFan }
            guard let range = fan.validRange else { throw ControlError.invalidRange }
            switch policy.mode {
            case .automatic: break
            case .fixed:
                guard let rpm = policy.rpm, rpm.isFinite, range.contains(rpm) else { throw ControlError.invalidRPM }
            case .sensor:
                guard let low = policy.low, let high = policy.high,
                      low.isFinite, high.isFinite, low < high,
                      (-20...150).contains(low), (-20...150).contains(high) else { throw ControlError.invalidThresholds }
                guard let sensor = snapshot.sensors.first(where: { $0.id == policy.sensorID }) else { throw ControlError.missingSensor }
                guard sensor.isFresh(at: now) else { throw ControlError.staleSensor }
            }
        }
    }

    public static func target(for policy: FanPolicy, fan: FanReading, temperature: Double?) -> Double? {
        guard fan.controlSupported, let range = fan.validRange else { return nil }
        switch policy.mode {
        case .automatic: return nil
        case .fixed:
            guard let rpm = policy.rpm, rpm.isFinite, range.contains(rpm) else { return nil }
            return rpm
        case .sensor:
            guard let temperature, temperature.isFinite, let low = policy.low, let high = policy.high,
                  low.isFinite, high.isFinite, high > low else { return nil }
            if temperature <= low { return range.lowerBound }
            if temperature >= high { return range.upperBound }
            let ratio = (temperature - low) / (high - low)
            return range.lowerBound + pow(ratio, 1.5) * (range.upperBound - range.lowerBound)
        }
    }
}

/// 每个会话单独平滑目标。 / Smooth target changes independently for each session.
public struct RampState: Sendable {
    private static let maximumSampleGap: TimeInterval = 3
    private static let predictionSeconds: TimeInterval = 2
    private static let maximumLeadCelsius = 3.0
    private static let descentRPMPerSecond = 200.0
    private var previous: Double?
    private var lowerSamples = 0
    private var lastSample: Date?
    private var lastUptime: TimeInterval?
    private var temperatures: [(uptime: TimeInterval, celsius: Double)] = []
    public init() {}

    /// 温控模式根据持续升温提前调速。 / Anticipate sustained heating in sensor mode.
    public mutating func requestedTarget(for policy: FanPolicy, fan: FanReading, sensor: SensorReading?,
                                         uptime: TimeInterval) -> Double? {
        guard policy.mode == .sensor, let temperature = sensor?.celsius, temperature.isFinite,
              let sampledAt = sensor?.sampledAt, let high = policy.high, sampledAt != lastSample else {
            return PolicyValidator.target(for: policy, fan: fan, temperature: sensor?.celsius)
        }
        if let previous = temperatures.last,
           uptime <= previous.uptime || uptime - previous.uptime > Self.maximumSampleGap || lastSample.map({ sampledAt < $0 }) == true {
            resetTemperatureTrend()
        }
        temperatures.removeAll { uptime - $0.uptime > 5 }
        temperatures.append((uptime, temperature))
        let headroom = max(0, high - temperature)
        // 短时突发只适度提前散热，剩余温差至少保留一半，实测达到上限才触发全速。
        let lead = min(Self.predictionSeconds * heatingRate, Self.maximumLeadCelsius, headroom * 0.5)
        return PolicyValidator.target(for: policy, fan: fan, temperature: temperature + lead)
    }

    mutating func resetTemperatureTrend() {
        temperatures.removeAll(keepingCapacity: true)
    }

    private var heatingRate: Double {
        guard temperatures.count >= 3, let first = temperatures.first, let last = temperatures.last,
              last.uptime - first.uptime >= 2 else { return 0 }
        let latest = temperatures.suffix(3)
        // 单次跳变以及跳变后的持平不会产生升温补偿。
        guard zip(latest, latest.dropFirst()).allSatisfy({ $0.celsius < $1.celsius }) else { return 0 }

        let count = Double(temperatures.count)
        let meanTime = temperatures.reduce(0) { $0 + ($1.uptime - last.uptime) } / count
        let meanTemperature = temperatures.reduce(0) { $0 + $1.celsius } / count
        var covariance = 0.0
        var variance = 0.0
        for sample in temperatures {
            let timeOffset = (sample.uptime - last.uptime) - meanTime
            covariance += timeOffset * (sample.celsius - meanTemperature)
            variance += timeOffset * timeOffset
        }
        let rate = covariance / variance
        return rate > 0.1 ? rate : 0
    }

    /// 新样本确认降速后按经过时间限速，全速立即响应。 / Limit descent by elapsed time after fresh samples confirm it, and apply maximum cooling immediately.
    public mutating func update(target: Double, sampleTime: Date, uptime: TimeInterval, fanRange: ClosedRange<Double>?) -> Double {
        guard target.isFinite else { return previous ?? 0 }
        guard lastSample != sampleTime else { return previous ?? target }
        let elapsed = max(0, uptime - (lastUptime ?? uptime))
        // 长时间未收到新样本时，需要重新确认降温。
        if elapsed > Self.maximumSampleGap { lowerSamples = 0 }
        lastSample = sampleTime
        lastUptime = uptime
        var commanded = target
        if let previous, let fanRange, fanRange.contains(previous), target < fanRange.upperBound {
            let descending = target < previous
            let descentConfirmed = descending && lowerSamples == 3
            // 已开始降速时越过死区收尾，避免停在目标上方。
            if !descentConfirmed, abs(previous - target) < min(100, (fanRange.upperBound - fanRange.lowerBound) * 0.01) {
                lowerSamples = 0
                return previous
            }
            if descending {
                lowerSamples = min(3, lowerSamples + 1)
                if lowerSamples < 3 { return previous }
                commanded = max(target, previous - Self.descentRPMPerSecond * elapsed)
            }
        }
        if commanded == target { lowerSamples = 0 }
        previous = commanded
        return commanded
    }
}

public enum TemperatureUnit: String, Codable, CaseIterable, Sendable {
    case celsius, fahrenheit
    public var symbol: String { self == .celsius ? "°C" : "°F" }
    public func display(_ celsius: Double) -> Double { self == .celsius ? celsius : celsius * 1.8 + 32 }
    public func celsius(from value: Double) -> Double { self == .celsius ? value : (value - 32) / 1.8 }
}
