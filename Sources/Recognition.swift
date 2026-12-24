import AVFoundation
import os
import Speech

enum SpeechEngine: String, CaseIterable {
    case apple = "Apple · on device"
    case whisper = "Whisper · local"
}

enum RecognitionFailure: String, Error {
    case missing = "Install whisper-cpp and the base model with setup-whisper.sh."
    case invalid = "Whisper model verification failed."
    case failed = "Whisper could not transcribe this recording."
}

enum Whisper {
    static let model = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/PalmTalk/ggml-base.bin")
    static var executable: String? {
        ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    static var installed: Bool {
        guard FileManager.default.fileExists(atPath: model.path) else { return false }
        #if canImport(CWhisper)
        return true
        #else
        return executable != nil
        #endif
    }

    static var backend: String {
        #if canImport(CWhisper)
        return "Native Whisper"
        #else
        return "Whisper CLI"
        #endif
    }

    // The CLI accepts a RIFF stream on stdin. No audio or transcript file is created.
    static func wave(_ pcm: [Int16]) -> Data {
        var bytes = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        let length = UInt32(pcm.count * 2)
        bytes.append(contentsOf: "RIFF".utf8)
        append(length + 36)
        bytes.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(16_000))
        append(UInt32(32_000))
        append(UInt16(2))
        append(UInt16(16))
        bytes.append(contentsOf: "data".utf8)
        append(length)
        pcm.withUnsafeBytes { bytes.append(contentsOf: $0) }
        return bytes
    }
}

@MainActor
final class Recognition {
    private let whisper = WhisperWorker()
    private var job: WhisperJob?
    private var analyzerTask: Task<Void, Never>?
    private var task: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var timeout: Task<Void, Never>?
    private var completion: ((String?, String?) -> Void)?
    private var generation = 0

    func cancel() {
        generation += 1
        completion = nil
        timeout?.cancel()
        job?.cancel()
        job = nil
        analyzerTask?.cancel()
        analyzerTask = nil
        task?.cancel()
        task = nil
        recognizer = nil
    }

    private func complete(_ id: Int, text: String? = nil, error: String? = nil) {
        guard generation == id else { return }
        let callback = completion
        cancel()
        callback?(text, error)
    }

    func transcribe(_ pcm: [Int16], engine: SpeechEngine, locale: String,
                    completion: @escaping (String?, String?) -> Void) {
        cancel()
        let id = generation
        self.completion = completion
        if engine == .whisper {
            let current = WhisperJob()
            job = current
            timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(90))
                if !Task.isCancelled { self?.complete(id, error: "Whisper timed out.") }
            }
            Task {
                do {
                    let text = try await whisper.recognize(pcm, language: String(locale.prefix(2)), job: current)
                    complete(id, text: text)
                } catch {
                    if !current.cancelled { Diagnostics.log.error("Whisper recognition failed") }
                    complete(id, error: (error as? RecognitionFailure ?? .failed).rawValue)
                }
            }
            return
        }

        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            if !Task.isCancelled { self?.complete(id, error: "Recognition timed out.") }
        }
        analyzerTask = Task {
            var analyzerError: String?
            if #available(macOS 26, *) {
                do {
                    if let text = try await LocalSpeech.recognize(pcm, language: locale) {
                        complete(id, text: text)
                        return
                    }
                } catch { analyzerError = speechError(error) }
            }
            guard !Task.isCancelled, id == generation else { return }
            legacyRecognition(pcm, locale: locale, id: id, analyzerError: analyzerError)
        }
    }

    private func legacyRecognition(_ pcm: [Int16], locale: String, id: Int, analyzerError: String?) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)),
              recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
            complete(id, error: analyzerError ?? "On-device speech unavailable. Try a different language or Whisper.")
            return
        }
        self.recognizer = recognizer
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let buffer = try? RemoteAudio.buffer(pcm, format: format) else {
            complete(id, error: "Couldn’t prepare voice audio.")
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.taskHint = .dictation
        task = recognizer.recognitionTask(with: request) { @Sendable [weak self] result, error in
            if let error {
                Diagnostics.log.error("Speech recognition failed with code \((error as NSError).code, privacy: .public)")
            }
            guard result?.isFinal == true || error != nil else { return }
            let text = result?.bestTranscription.formattedString ?? ""
            let problem = error.map(speechError) ?? analyzerError ?? speechError(SpeechInputError.noSpeech)
            Task { @MainActor in
                self?.complete(id, text: text, error: text.isEmpty ? problem : nil)
            }
        }
        request.append(buffer)
        request.endAudio()
    }
}
