import Foundation
import Observation

/// 只记录拍摄规格和构图。位置权限、拍摄地点、测光和锁定值均不跨预设覆盖。
struct ShootingConfiguration: Codable, Equatable {
    let cameraAID: String
    let cameraBID: String
    let preset: ResolutionPreset
    let layout: PreviewLayout
    let mode: RecordingMode
    let hdr: Bool
    let spatialAudio: Bool
    let stabilizeA: Bool
    let stabilizeB: Bool
    let framing: PiPFraming

    var isValid: Bool {
        let pip = framing.composition
        return !cameraAID.isEmpty && !cameraBID.isEmpty && cameraAID != cameraBID &&
            framing.isValid && (0...1).contains(pip.center.x) && (0...1).contains(pip.center.y) &&
            (PiPComposition.minimumWidthFraction...PiPComposition.maximumWidthFraction).contains(pip.widthFraction)
            && pip.cornerRadiusFraction <= 0.5
    }

    func needsSessionChange(from other: ShootingConfiguration) -> Bool {
        cameraAID != other.cameraAID || cameraBID != other.cameraBID || preset != other.preset ||
            mode != other.mode || hdr != other.hdr || (mode == .dualFiles && spatialAudio != other.spatialAudio)
    }

    /// 只在实际硬件配置与要求一致时提交。普通切镜允许自动回退，命名预设不能悄悄改变规格。
    func checkApplied(_ actual: ShootingConfiguration?) throws {
        guard let actual else { throw ShootingPresetError.missingCamera }
        if actual.preset != preset { throw ShootingPresetError.unsupportedResolution }
        if actual.hdr != hdr { throw ShootingPresetError.unsupportedHDR }
        guard actual == self else { throw ShootingPresetError.sessionUnavailable }
    }

    func apply(change: () throws -> ShootingConfiguration?, restore: () throws -> Void) throws {
        do {
            try checkApplied(try change())
        } catch {
            let reason = error.localizedDescription
            do { try restore() }
            catch { throw ShootingPresetError.recoveryFailed("\(reason)（\(error.localizedDescription)）") }
            throw ShootingPresetError.reverted(reason)
        }
    }
}

struct ShootingPreset: Identifiable, Codable, Equatable {
    let id: UUID
    let name: String
    let configuration: ShootingConfiguration
}

enum ShootingPresetError: LocalizedError, Equatable {
    case invalidName, duplicateName, invalidData, busy, missingCamera, incompatiblePair
    case unsupportedResolution, unsupportedHDR, sessionUnavailable
    case reverted(String), recoveryFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidName: return "请填写预设名称"
        case .duplicateName: return "已有同名预设，请换个名字"
        case .invalidData: return "预设数据异常，原有内容已保留"
        case .busy: return "请在倒计时、录制和收尾结束后再切换预设"
        case .missingCamera: return "找不到预设中的镜头，仍使用当前设置"
        case .incompatiblePair: return "当前设备无法同时使用这两个镜头"
        case .unsupportedResolution: return "镜头组合不支持预设的分辨率或帧率"
        case .unsupportedHDR: return "无法按预设使用 10-bit HDR 和 HEVC"
        case .sessionUnavailable: return "双摄尚未就绪，请稍后再试"
        case .reverted(let reason): return "未能应用预设，已恢复原设置。\(reason)"
        case .recoveryFailed(let reason): return "无法恢复原预览，请重新选择镜头。\(reason)"
        }
    }
}

/// 逐条存储和解析。单条损坏或来自新版的未知数据不应使其余预设丢失。
@Observable
final class ShootingPresetStore {
    static let storageKey = "shooting.presets.v1"
    private let defaults: UserDefaults
    private(set) var presets: [ShootingPreset] = []
    private var unreadable: [Any] = []
    private(set) var blocked = false
    var hasUnreadableData: Bool { blocked || !unreadable.isEmpty }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        guard let saved = defaults.object(forKey: Self.storageKey) else { return }
        guard let items = saved as? [Any] else { blocked = true; return }
        for item in items {
            guard let data = item as? Data,
                  let value = try? JSONDecoder().decode(ShootingPreset.self, from: data),
                  value.configuration.isValid,
                  !value.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !presets.contains(where: { $0.id == value.id }) else {
                unreadable.append(item)
                continue
            }
            presets.append(value)
        }
    }

    func save(name: String, configuration: ShootingConfiguration, replacing id: UUID? = nil) throws {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw ShootingPresetError.invalidName }
        guard configuration.isValid else { throw ShootingPresetError.invalidData }
        guard !presets.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(clean) == .orderedSame })
        else { throw ShootingPresetError.duplicateName }
        let value = ShootingPreset(id: id ?? UUID(), name: clean, configuration: configuration)
        var next = presets
        if let id {
            guard let index = next.firstIndex(where: { $0.id == id }) else { throw ShootingPresetError.invalidData }
            next[index] = value
        } else {
            next.insert(value, at: 0)
        }
        try commit(next)
    }

    func delete(id: UUID) throws {
        guard !blocked, presets.contains(where: { $0.id == id }) else { throw ShootingPresetError.invalidData }
        // 存储里若有重复的有效 ID，删除时一起去掉。否则重启会把隐藏的旧副本当成新预设。
        let retained = unreadable.filter { item in
            guard let data = item as? Data,
                  let record = try? JSONDecoder().decode(ShootingPreset.self, from: data),
                  record.configuration.isValid else { return true }
            return record.id != id
        }
        try commit(presets.filter { $0.id != id }, retaining: retained)
    }

    private func commit(_ next: [ShootingPreset], retaining retained: [Any]? = nil) throws {
        guard !blocked else { throw ShootingPresetError.invalidData }
        let records = try next.map { try JSONEncoder().encode($0) as Any }
        if let retained { unreadable = retained }
        defaults.set(records + unreadable, forKey: Self.storageKey)
        presets = next
    }
}
