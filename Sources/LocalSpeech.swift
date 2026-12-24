import AVFoundation
import Speech

enum LocalModelStatus: Equatable {
    case checking, ready, installable, downloading, legacy, failed(String)
}

enum RemoteAudio {
    // Remove the offset introduced by predictor drift. Bound amplification so
    // very quiet background noise does not become full-scale speech.
    static func prepare(_ input: [Int16]) -> [Int16] {
        guard !input.isEmpty else { return [] }
        let mean = input.reduce(0.0) { $0 + Double($1) } / Double(input.count)
        let peak = input.reduce(0.0) { max($0, abs(Double($1) - mean)) }
        guard peak >= 70 else { return [] }
        let gain = min(12, 26_000 / peak)
        return input.map { Int16(clamping: Int(((Double($0) - mean) * gain).rounded())) }
    }

    static func buffer(_ samples: [Int16], format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard !samples.isEmpty, format.channelCount == 1, format.sampleRate > 0 else {
            throw SpeechInputError.invalidFormat
        }
        let ratio = 16_000 / format.sampleRate
        let count = Int((Double(samples.count) / ratio).rounded())
        let tail = Int(format.sampleRate * 0.35)
        let frames = AVAudioFrameCount(count + tail)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw SpeechInputError.invalidFormat
        }
        buffer.frameLength = frames
        func sample(at index: Int) -> Int16 {
            guard index < count else { return 0 }
            let offset = Double(index) * ratio
            let lower = min(Int(offset), samples.count - 1)
            let upper = min(lower + 1, samples.count - 1)
            let start = Double(samples[lower])
            return Int16(start + (Double(samples[upper]) - start) * (offset - Double(lower)))
        }
        if let channel = buffer.int16ChannelData?[0] {
            for i in 0..<Int(frames) { channel[i] = sample(at: i) }
        } else if let channel = buffer.floatChannelData?[0] {
            for i in 0..<Int(frames) { channel[i] = Float(sample(at: i)) / 32768 }
        } else { throw SpeechInputError.invalidFormat }
        return buffer
    }
}

enum SpeechInputError: Error {
    case invalidFormat, noSpeech
}

func speechError(_ error: Error) -> String {
    if error is SpeechInputError { return "No speech recognized. Try a longer phrase closer to the remote." }
    let failure = error as NSError
    return "\(failure.localizedDescription) (\(failure.domain) \(failure.code))"
}

@available(macOS 26, *)
enum LocalSpeech {
    private static func module(_ language: String) async -> SpeechTranscriber? {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language))
        else { return nil }
        return SpeechTranscriber(locale: locale, preset: .transcription)
    }

    static func check(_ language: String, install: Bool) async -> LocalModelStatus {
        guard let transcriber = await module(language) else { return .legacy }
        do {
            if install, let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
            switch await AssetInventory.status(forModules: [transcriber]) {
            case .installed: return .ready
            case .supported, .downloading: return .installable
            default: return .legacy
            }
        } catch { return .failed(speechError(error)) }
    }

    static func recognize(_ samples: [Int16], language: String) async throws -> String? {
        guard let transcriber = await module(language),
              await AssetInventory.status(forModules: [transcriber]) == .installed,
              let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        else { return nil }
        try Task.checkCancellation()
        let input = AnalyzerInput(buffer: try RemoteAudio.buffer(samples, format: format))
        let stream = AsyncStream<AnalyzerInput> { continuation in
            continuation.yield(input)
            continuation.finish()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let results = Task {
            var text = ""
            for try await result in transcriber.results {
                text += String(result.text.characters)
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return try await withTaskCancellationHandler {
            do {
                try await analyzer.start(inputSequence: stream)
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                let text = try await results.value
                guard !text.isEmpty else { throw SpeechInputError.noSpeech }
                return text
            } catch {
                results.cancel()
                await analyzer.cancelAndFinishNow()
                throw error
            }
        } onCancel: {
            results.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}
