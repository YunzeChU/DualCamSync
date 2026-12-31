import SwiftUI

/// DualCamSync 应用入口
/// - 主界面：CameraView（双摄预览 + 液态玻璃控制层）
/// - 全应用深色外观（相机 App 惯例）
@main
struct DualCamSyncApp: App {
    init() {
        let info = Bundle.main.infoDictionary ?? [:]
        print("DCS build=\(info["CFBundleVersion"] ?? "unknown") revision=\(info["DCSGitRevision"] ?? "unknown")")
    }
    // 应用级方向锁（录制中锁界面方向，见 AppDelegate 注释）
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            #if DEBUG && targetEnvironment(simulator)
            // 启动测试宿主时不运行真实取景页，避免载入恢复目录或触发权限流程。
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
                Color.black.ignoresSafeArea()
            } else {
                capture
            }
            #else
            capture
            #endif
        }
    }

    private var capture: some View {
        CameraView(appDelegate: appDelegate)
            .preferredColorScheme(.dark)
            .statusBarHidden(true)
    }
}
