import SwiftUI
import UIKit

extension View {
    func captureChoiceBackground(active: Bool, emphasis: Bool = false) -> some View {
        let fill: Color = active ? (emphasis ? .yellow : .black.opacity(0.42)) : .white.opacity(0.12)
        return background(fill, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                if active && !emphasis {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(.yellow.opacity(0.9), lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
    }

    func glassCapsule() -> some View {
        background {
            Capsule().fill(.black.opacity(0.35))
                .glassEffect(.regular, in: .capsule)
                .allowsHitTesting(false)
        }
    }
}

/// 取景页的安全区来自真实窗口。面板与快门共用同一组边界，避免小屏横向时互相覆盖。
struct CapturePanelLayout {
    let frame: CGRect
    let landscape: Bool
    let shadeStart: CGFloat

    static func bottomBarInset(_ insets: UIEdgeInsets) -> CGFloat { CaptureControlLayout.bottomOffset(insets.bottom) }
    static func sideBarInset(_ insets: UIEdgeInsets) -> CGFloat { CaptureControlLayout.sideOffset(insets.right) }

    init(size: CGSize, insets: UIEdgeInsets, recording: Bool) {
        landscape = size.width > size.height
        let top = max(8, insets.top + 4) + (recording ? 46 : 0)
        let leading = max(4, insets.left + 4)
        let trailing = landscape ? Self.sideBarInset(insets) + 94 : max(4, insets.right + 4)
        let bottom = landscape ? max(12, insets.bottom + 6) : Self.bottomBarInset(insets) + 94
        let areaWidth = max(0, size.width - leading - trailing)
        let areaHeight = max(0, size.height - top - bottom)
        let width = min(374, areaWidth)
        let height = min(600, areaHeight)
        let x = leading + (areaWidth - width) * (landscape ? 1 : 0.5)
        let y = top + (areaHeight - height) * (landscape ? 0.5 : 1)
        frame = CGRect(x: x, y: y, width: width, height: height)
        shadeStart = min(1, max(0, landscape ? x / max(1, size.width) : y / max(1, size.height)))
    }

    var shade: LinearGradient {
        LinearGradient(stops: [
            .init(color: .black.opacity(0.18), location: 0),
            .init(color: .black.opacity(0.81), location: shadeStart),
            .init(color: .black.opacity(0.88), location: 1)
        ], startPoint: landscape ? .leading : .top, endPoint: landscape ? .trailing : .bottom)
    }
}

@Observable
final class CapturePanelScrollState {
    static let bottomPadding: CGFloat = 16
    var hasMore = false

    static func moreBelow(contentHeight: CGFloat, visibleEnd: CGFloat, viewportHeight: CGFloat) -> Bool {
        let end = contentHeight - bottomPadding
        return viewportHeight > 0 && end > viewportHeight + 0.5 && end > visibleEnd + 0.5
    }
}

/// 标题和关闭键固定，滚动区可随安全区缩短。单独的透明命中层拦截面板空白，
/// 避免误点下方的取景或收起遮罩。玻璃效果只用于小控件。
struct CapturePanel<Content: View>: View {
    let title: String
    let onDismiss: () -> Void
    private let content: Content
    @Environment(CameraManager.self) private var camera
    @State private var scrollState = CapturePanelScrollState()

    init(title: String, onDismiss: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.title = title
        self.onDismiss = onDismiss
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text(title).font(.title3.bold()).accessibilityAddTraits(.isHeader).layoutPriority(1)
                Spacer()
                if scrollState.hasMore {
                    ViewThatFits(in: .horizontal) {
                        Label("上滑查看更多", systemImage: "arrow.up").fixedSize()
                        Label("上滑", systemImage: "arrow.up").fixedSize()
                        Image(systemName: "arrow.up")
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.83))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .accessibilityLabel("下方还有更多选项")
                    .allowsHitTesting(false)
                }
                GlassIconButton(systemImage: "xmark", size: 44, action: onDismiss)
                    .accessibilityLabel("关闭\(title)")
            }
            .padding(.horizontal, 16)
            if camera.isRecording, let alert = recordingAlert {
                Label(alert, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.yellow)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            }
            ScrollView(.vertical, showsIndicators: true) {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, CapturePanelScrollState.bottomPadding)
            }
            .scrollIndicators(.visible)
            .scrollIndicatorsFlash(onAppear: true)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                CapturePanelScrollState.moreBelow(contentHeight: geometry.contentSize.height,
                                                  visibleEnd: geometry.visibleRect.maxY,
                                                  viewportHeight: geometry.containerSize.height)
            } action: { _, hasMore in
                scrollState.hasMore = hasMore
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.white)
        .background {
            Color.clear.contentShape(Rectangle()).onTapGesture {}.accessibilityHidden(true)
        }
        .accessibilityAction(.escape, onDismiss)
    }

    private var recordingAlert: String? {
        if camera.recordingStorage.snapshot.isLow { return camera.recordingStorage.snapshot.hint }
        return camera.recordingProgressHint ?? camera.pressureHint ?? camera.degradationBanner
    }
}

/// 常用选项一次轻点即切换，较大文字改为逐行显示。
struct CaptureChoices<Item: Hashable>: View {
    let values: [Item]
    let selected: Item
    let label: (Item) -> String
    var emphasis = false
    var enabled: (Item) -> Bool = { _ in true }
    let select: (Item) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize >= .xxLarge
            ? AnyLayout(VStackLayout(spacing: 5))
            : AnyLayout(HStackLayout(spacing: 5))
        layout {
            ForEach(values, id: \.self) { value in
                let active = value == selected
                let available = enabled(value)
                let tint: Color = active ? (emphasis ? .black : .yellow) : .white
                Button {
                    if available && !active { select(value) }
                } label: {
                    Text(label(value))
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(tint)
                        .captureChoiceBackground(active: active, emphasis: emphasis)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!available)
                .opacity(available || active ? 1 : 0.48)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }
}
