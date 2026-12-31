import AVFoundation
import Combine
import SwiftUI
import UIKit

enum ReframeClock {
    static func label(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 && seconds < Double(Int.max) / 1000 else { return "--:--" }
        let total = Int((seconds * 100).rounded())
        return String(format: "%02ld:%02ld.%02ld", total / 6000, (total / 100) % 60, total % 100)
    }
}

/// 底层只播放当前合成计划。手势过程中画出目标位置，松手后仅替换一次合成计划。
@MainActor
struct ReframePlayback: View {
    let editor: ReframeEditorModel
    let plan: ReframePlan
    @GestureState private var translation: CGSize = .zero
    @State private var scrubbing = false
    @State private var scrubTime: Double = 0
    @State private var lastSeek: TimeInterval = 0

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in
                let fit = AVMakeRect(aspectRatio: plan.renderSize, insideRect: CGRect(origin: .zero, size: proxy.size))
                if fit.width > 0 && fit.height > 0 {
                    ZStack {
                        #if DEBUG && targetEnvironment(simulator)
                        if let still = editor.previewStill {
                            Image(decorative: still, scale: 1).resizable().scaledToFit()
                        } else {
                            ReframePlayerLayer(player: editor.player)
                        }
                        #else
                        ReframePlayerLayer(player: editor.player)
                        #endif
                        if editor.playbackFailed {
                            Button("预览失败，重新加载") { editor.retryPreview() }
                                .buttonStyle(.borderedProminent)
                        } else if editor.canEdit && !editor.playing {
                            handle(in: fit.size)
                        }
                    }
                    .frame(width: fit.width, height: fit.height)
                    .clipShape(Rectangle())
                    .position(x: fit.midX, y: fit.midY)
                }
            }
            scrubber
            controls
        }
        .onReceive(Timer.publish(every: 0.12, on: .main, in: .common).autoconnect()) { _ in
            if !scrubbing && !editor.work.busy { editor.refreshPosition() }
        }
    }

    private func handle(in size: CGSize) -> some View {
        let framing = editor.displayedEdit.moving(by: translation, in: size)
        let rect = framing.pipRect(in: size)
        return Rectangle()
            .strokeBorder(.yellow, style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
            .overlay {
                if translation != .zero || editor.draft != nil {
                    Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                        .padding(4)
                        .background(.black.opacity(0.6), in: Circle())
                }
            }
            .frame(width: rect.width, height: rect.height)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .position(x: rect.midX, y: rect.midY)
            .gesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .global)
                    .updating($translation) { drag, shift, _ in shift = drag.translation }
                    .onEnded { drag in
                        guard !editor.needsRender else { return }
                        editor.apply(editor.edit.moving(by: drag.translation, in: size))
                    }
            )
            .accessibilityLabel("小窗位置")
            .accessibilityHint("拖动小窗，松手更新预览")
    }

    private var scrubber: some View {
        Slider(value: Binding(get: { scrubbing ? scrubTime : editor.position }, set: { time in
            scrubTime = time
            let now = ProcessInfo.processInfo.systemUptime
            if !scrubbing || now - lastSeek > 0.1 {
                lastSeek = now
                editor.seek(to: time)
            }
        }), in: 0...plan.duration, onEditingChanged: { dragging in
            if dragging {
                editor.pause()
                scrubTime = editor.position
            } else {
                editor.seek(to: scrubTime)
            }
            scrubbing = dragging
        })
        .tint(.yellow)
        .accessibilityLabel("视频进度")
        .accessibilityValue(ReframeClock.label(editor.position))
        .overlay {
            GeometryReader { proxy in
                ForEach(plan.switchTimes, id: \.self) { time in
                    Capsule().fill(.white)
                        .frame(width: 2, height: 8)
                        .position(x: 14 + CGFloat(time / plan.duration) * max(0, proxy.size.width - 28),
                                  y: 4)
                }
            }
            .allowsHitTesting(false)
        }
    }

    private var controls: some View {
        HStack(spacing: 1) {
            Button { editor.togglePlayback() } label: {
                Image(systemName: editor.playing ? "pause.fill" : "play.fill").frame(width: 42, height: 44)
            }
            .accessibilityLabel(editor.playing ? "暂停" : "播放")
            .disabled(editor.playbackFailed || editor.needsRender)
            Button { step(-1) } label: {
                Image(systemName: "backward.frame.fill").frame(width: 42, height: 44)
            }
            .accessibilityLabel("上一帧")
            Button { step(1) } label: {
                Image(systemName: "forward.frame.fill").frame(width: 42, height: 44)
            }
            .accessibilityLabel("下一帧")
            Spacer(minLength: 2)
            VStack(alignment: .trailing, spacing: 2) {
                let time = scrubbing ? scrubTime : editor.position
                Text("主画面 \(editor.edit.primary(at: time).displayName)")
                    .font(.caption.bold()).foregroundStyle(.yellow)
                Text("\(ReframeClock.label(time)) / \(ReframeClock.label(plan.duration))")
                    .font(.caption.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
            }
        }
        .buttonStyle(.plain)
    }

    private func step(_ direction: Double) {
        editor.pause()
        editor.seek(to: editor.position + direction * editor.frame)
    }
}

private struct ReframePlayerLayer: UIViewRepresentable {
    let player: AVPlayer
    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var video: AVPlayerLayer { layer as! AVPlayerLayer }
    }
    func makeUIView(context: Context) -> Surface {
        let view = Surface(frame: .zero)
        view.video.videoGravity = .resizeAspect
        view.video.player = player
        return view
    }
    func updateUIView(_ view: Surface, context: Context) {
        if view.video.player !== player { view.video.player = player }
    }
    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        view.video.player = nil
    }
}
