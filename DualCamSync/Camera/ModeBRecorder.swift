import AVFoundation
import Foundation

/// 每段捕获独立输出、URL 和回调；保留原 MovieFileOutput 空间音频路径。
final class ModeBRecorder: NSObject, AVCaptureFileOutputRecordingDelegate {
    private var outputA: AVCaptureMovieFileOutput?
    private var outputB: AVCaptureMovieFileOutput?
    // Framework calls and their completion processing share one execution domain.
    // A stop from the old segment must finish before outputs can be reused.
    private let recordingQueue = DispatchQueue(label: "com.dualcamsync.dual-recording")
    private var active: Context?
    struct CompletionResult {
        let successURLs: [URL]
        let failedURLs: [URL]
        let error: Error?
    }
    struct CompletionEvent {
        let peerToStop: Int?
        let result: CompletionResult?
    }
    /// Per-segment bookkeeping, independent of delegate arrival order. A stale URL
    /// or duplicate callback cannot finish a route twice or stop a reused output.
    struct CompletionState {
        let urls: [URL]
        private var completed = Set<Int>()
        private var successful = Set<Int>()
        private var firstError: Error?

        init(urls: [URL]) { self.urls = urls }

        mutating func abort(error: Error) {
            if firstError == nil { firstError = error }
        }

        mutating func finish(index: Int, url: URL, error: Error?) -> CompletionEvent? {
            guard urls.indices.contains(index), urls[index] == url,
                  completed.insert(index).inserted else { return nil }
            var peerToStop: Int?
            if ModeBRecorder.recordingSucceeded(error: error) {
                successful.insert(index)
            } else {
                if firstError == nil { firstError = error }
                let peer = 1 - index
                // Once both outputs finished, active may be replaced by a new
                // segment. Never send stop to the already-finished peer then.
                if !completed.contains(peer) { peerToStop = peer }
            }
            guard completed.count == urls.count else {
                return .init(peerToStop: peerToStop, result: nil)
            }
            let successURLs = urls.enumerated().compactMap {
                successful.contains($0.offset) ? $0.element : nil
            }
            return .init(peerToStop: nil,
                         result: .init(successURLs: successURLs,
                                       failedURLs: urls.filter { !successURLs.contains($0) },
                                       error: firstError))
        }
    }
    private final class Context {
        let outputs: [AVCaptureMovieFileOutput]
        let urls: [URL]
        let finished: (([URL]) -> Void)?
        let failed: ((Error, [URL], [URL]) -> Void)?
        var completion: CompletionState
        init(outputs: [AVCaptureMovieFileOutput], urls: [URL],
             finished: (([URL]) -> Void)?, failed: ((Error, [URL], [URL]) -> Void)?) {
            self.outputs = outputs
            self.urls = urls
            self.finished = finished
            self.failed = failed
            self.completion = CompletionState(urls: urls)
        }
    }
    /// 开始时捕获，调用方必须在 start 前设置。
    var onFinished: (([URL]) -> Void)?
    var onError: ((Error, [URL], [URL]) -> Void)?
    var isRecording: Bool {
        recordingQueue.sync { active != nil }
    }
    func attach(outputA: AVCaptureMovieFileOutput, outputB: AVCaptureMovieFileOutput) {
        recordingQueue.sync {
            self.outputA = outputA
            self.outputB = outputB
        }
    }
    func detach() {
        recordingQueue.sync {
            outputA = nil
            outputB = nil
        }
        // active 保留旧输出，直到其真实回调完成。
    }
    func start() throws {
        try recordingQueue.sync {
        guard let outputA, let outputB else {
            throw CameraError.recordingFailed("录制输出未就绪，请重新选择镜头组合")
        }
        guard active == nil, !outputA.isRecording, !outputB.isRecording else {
            throw CameraError.recordingFailed("上一段视频仍在收尾，请稍候")
        }
        let id = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory
        let urls = ["A", "B"].map { dir.appendingPathComponent("DCS_\(id)_\($0).mp4") }
        active = Context(outputs: [outputA, outputB], urls: urls,
                         finished: onFinished, failed: onError)
        outputA.startRecording(to: urls[0], recordingDelegate: self)
        outputB.startRecording(to: urls[1], recordingDelegate: self)
        }
    }
    func stop() {
        recordingQueue.async { [weak self] in
            self?.active?.outputs.forEach { $0.stopRecording() }
        }
    }
    /// 等待真实完成回调，成功文件仍交付保存；不超时复用未知状态输出。
    func abort(error: Error) {
        recordingQueue.async { [weak self] in
            self?.active?.completion.abort(error: error)
            self?.active?.outputs.forEach { $0.stopRecording() }
        }
    }
    static func recordingSucceeded(error: Error?) -> Bool {
        guard let error else { return true }
        return ((error as NSError).userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? NSNumber)?.boolValue == true
    }
    func fileOutput(_ output: AVCaptureFileOutput,
                    didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        recordingQueue.async { [weak self] in
        guard let self, let context = self.active,
              let index = context.outputs.firstIndex(where: { $0 === output }),
              let event = context.completion.finish(index: index, url: outputFileURL,
                                                    error: error) else {
            return
        }
        let otherToStop = event.peerToStop.map { context.outputs[$0] }
        // A synchronous framework callback only enqueues its work; it cannot
        // reenter bookkeeping while a stop or both starts are still running.
        otherToStop?.stopRecording()
        guard let result = event.result else { return }
        self.active = nil
        DispatchQueue.main.async {
            if let resultError = result.error {
                context.failed?(resultError, result.successURLs, result.failedURLs)
            } else {
                context.finished?(result.successURLs)
            }
        }
        }
    }
}
