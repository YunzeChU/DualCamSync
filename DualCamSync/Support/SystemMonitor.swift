import Foundation
import Observation

/// 系统状态监控：设备温度（thermalState）与内存压力
/// -------------------------------------------------------------
/// 压力变化只更新提示。当前录制绝不因这些预警停录或改动采集配置。
@Observable
final class SystemMonitor {

    enum Level: Equatable {
        case normal
        case warning
        case critical
    }

    private(set) var thermalLevel: Level = .normal
    private(set) var memoryLevel: Level = .normal

    var startBlocked: Bool { thermalLevel == .critical }
    @ObservationIgnored private var thermalObserver: NSObjectProtocol?
    @ObservationIgnored private var memorySource: DispatchSourceMemoryPressure?

    /// 开始监听（应用启动后调用一次）
    func start() {
        // 温度监听：系统通知 + 初始值
        guard thermalObserver == nil else { return }
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in self?.refreshTemperature() }
        refreshTemperature()

        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                             queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, let source = self.memorySource else { return }
            let data = source.data
            self.updateMemory(critical: data.contains(.critical), warning: data.contains(.warning))
        }
        source.resume()
        memorySource = source
    }

    func stop() {
        memorySource?.cancel()
        memorySource = nil
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
        thermalObserver = nil
    }

    deinit { stop() }

    // MARK: - 温度

    func refreshTemperature() {
        updateTemperature(ProcessInfo.processInfo.thermalState)
    }

    func updateTemperature(_ state: ProcessInfo.ThermalState) {
        let level: Level
        switch state {
        case .nominal, .fair:
            level = .normal
        case .serious:
            level = .warning
        case .critical:
            level = .critical
        @unknown default:
            level = .normal
        }
        guard level != thermalLevel else { return }
        thermalLevel = level
    }

    // MARK: - 内存

    func updateMemory(critical: Bool, warning: Bool) {
        let level: Level
        if critical {
            level = .critical
        } else if warning {
            level = .warning
        } else {
            level = .normal
        }
        guard level != memoryLevel else { return }
        memoryLevel = level
    }
}
