import SwiftUI
import UIKit

/// 常驻缺失项说明只占取景区，保留功能、待保存和返回入口。
struct CapturePermissionNotice: View {
    let issue: String
    let restricted: Bool

    var body: some View {
        ViewThatFits(in: .vertical) {
            notice.fixedSize(horizontal: false, vertical: true)
            ScrollView { notice }
        }
        .frame(maxWidth: 400)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var notice: some View {
        VStack(spacing: 14) {
            Image(systemName: "video.slash")
                .font(.largeTitle)
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            Text(issue)
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            if restricted {
                Text("请检查“屏幕使用时间”或设备管理限制。解除限制后，回到这里即可继续。")
                    .foregroundStyle(.white.opacity(0.84))
            } else {
                Text("在系统设置中允许访问，返回后自动恢复取景。")
                    .foregroundStyle(.white.opacity(0.84))
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Text("打开系统设置")
                        .font(.headline)
                        .foregroundStyle(.black)
                        .padding(.horizontal, 22)
                        .frame(minHeight: 48)
                        .background(.yellow, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            Text("仍可通过“功能”里的“拍后合成”编辑两段视频。")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.8))
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
    }
}
