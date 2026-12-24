import CryptoKit
import Foundation
import os
#if canImport(CWhisper)
import CWhisper
#endif

enum Diagnostics {
    static let log = Logger(subsystem: "local.palmtalk.controller", category: "runtime")
}

// A job may be cancelled before launch, during model loading, or during inference.
final class WhisperJob: Sendable {
    private struct State {
        var cancelled = false
        var process: Process?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var cancelled: Bool { state.withLock { $0.cancelled } }

    func cancel() {
        let process = state.withLock { state in
            state.cancelled = true
            return state.process
        }
        guard let process, process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak process] in
            if let process, process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    func run(_ process: Process, input: Data) throws -> Data {
        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try state.withLock { state in
            guard !state.cancelled else { throw CancellationError() }
            try process.run()
            state.process = process
        }
        defer { state.withLock { $0.process = nil } }
        let written = DispatchGroup()
        let writeFailed = OSAllocatedUnfairLock(initialState: false)
        written.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let writer = stdin.fileHandleForWriting
            defer {
                try? writer.close()
                written.leave()
            }
            do { try writer.write(contentsOf: input) }
            catch { writeFailed.withLock { $0 = true } }
        }
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        written.wait()
        guard !cancelled else { throw CancellationError() }
        guard process.terminationStatus == 0, !writeFailed.withLock({ $0 }) else {
            throw RecognitionFailure.failed
        }
        return output
    }
}

private struct ModelVersion: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modified: Date
    let changed: Date

    init(_ url: URL) throws {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw RecognitionFailure.missing }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        func date(_ time: timespec) -> Date {
            Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
        }
        modified = date(info.st_mtimespec)
        changed = date(info.st_ctimespec)
    }
}

#if canImport(CWhisper)
private final class NativeModel {
    let context: OpaquePointer

    init(bytes: Data) throws {
        let loaded = bytes.withUnsafeBytes { buffer in
            palm_load(UnsafeMutableRawPointer(mutating: buffer.baseAddress), buffer.count)
        }
        guard let loaded else { throw RecognitionFailure.invalid }
        context = loaded
    }

    deinit { whisper_free(context) }

    func transcribe(_ pcm: [Int16], language: String, job: WhisperJob) throws -> String {
        guard let state = whisper_init_state(context) else { throw RecognitionFailure.failed }
        defer { whisper_free_state(state) }
        let samples = pcm.map { Float($0) / 32768 }
        let code = palm_decode(context, state, samples, Int32(samples.count), language, { ptr in
            guard let ptr else { return true }
            return Unmanaged<WhisperJob>.fromOpaque(ptr).takeUnretainedValue().cancelled
        }, Unmanaged.passUnretained(job).toOpaque())
        guard !job.cancelled else { throw CancellationError() }
        guard code == 0 else { throw RecognitionFailure.failed }
        var text = ""
        for index in 0..<whisper_full_n_segments_from_state(state) {
            if let part = whisper_full_get_segment_text_from_state(state, index) {
                text += String(cString: part)
            }
        }
        return text
    }
}
#endif

// Serialize all work, including cancelled jobs still unwinding. Only model weights
// survive between native calls. The per-utterance decoding state is released.
actor WhisperWorker {
    private var verified: ModelVersion?
    #if canImport(CWhisper)
    private var model: NativeModel?
    #endif

    func recognize(_ pcm: [Int16], language: String, job: WhisperJob) throws -> String {
        guard !job.cancelled else { throw CancellationError() }
        let version = try ModelVersion(Whisper.model)
        if version != verified {
            let bytes = try Data(contentsOf: Whisper.model)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard digest == "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe",
                  try ModelVersion(Whisper.model) == version else { throw RecognitionFailure.invalid }
            guard !job.cancelled else { throw CancellationError() }
            #if canImport(CWhisper)
            model = try NativeModel(bytes: bytes)
            #endif
            verified = version
        }
        guard !job.cancelled else { throw CancellationError() }
        #if canImport(CWhisper)
        guard let model else { throw RecognitionFailure.failed }
        return try model.transcribe(pcm, language: language, job: job)
        #else
        guard let executable = Whisper.executable else { throw RecognitionFailure.missing }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-m", Whisper.model.path, "-l", language, "-nt", "-np", "-f", "-"]
        let output = try job.run(process, input: Whisper.wave(pcm))
        return String(decoding: output, as: UTF8.self)
        #endif
    }
}
