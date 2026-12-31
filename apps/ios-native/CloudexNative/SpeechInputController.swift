import AVFoundation
import Speech

@MainActor
final class SpeechInputController: ObservableObject {
    @Published private(set) var isRecording = false
    @Published var errorMessage: String?

    private lazy var engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var tapInstalled = false
    private var sessionActive = false
    private var recordingID: UUID?

    func start(onText: @escaping @MainActor (String) -> Void) {
        guard recordingID == nil else { return }
        let id = UUID()
        recordingID = id
        Task { [weak self] in await self?.record(id: id, onText: onText) }
    }

    private func record(id: UUID, onText: @escaping @MainActor (String) -> Void) async {
        guard recordingID == id else { return }
        let speechAllowed = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
        guard recordingID == id else { return }
        guard speechAllowed else {
            stop()
            errorMessage = cloudexLocalized("请在系统设置中允许麦克风和语音识别")
            return
        }
        let microphoneAllowed = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
        guard recordingID == id else { return }
        guard microphoneAllowed else {
            stop()
            errorMessage = cloudexLocalized("请在系统设置中允许麦克风和语音识别")
            return
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale.current), recognizer.isAvailable else {
            stop()
            errorMessage = cloudexLocalized("当前语言暂时无法识别")
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            sessionActive = true
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            self.request = request
            let input = engine.inputNode
            input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
                request.append(buffer)
            }
            tapInstalled = true
            engine.prepare()
            try engine.start()
            isRecording = true
            recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor in
                    guard let self, self.recordingID == id else { return }
                    if let result { onText(result.bestTranscription.formattedString) }
                    if error != nil || result?.isFinal == true { self.stop() }
                }
            }
        } catch {
            stop()
            errorMessage = cloudexLocalized("无法开始录音：%@", error.localizedDescription)
        }
    }

    func stop() {
        // Invalidate callbacks even if permission is still pending.
        recordingID = nil
        // Merely leaving a conversation must not synchronously touch the audio server.
        guard sessionActive || tapInstalled || request != nil || recognitionTask != nil else { return }
        if engine.isRunning { engine.stop() }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        request?.endAudio()
        recognitionTask?.cancel()
        recognitionTask = nil
        request = nil
        isRecording = false
        if sessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            sessionActive = false
        }
    }
}
