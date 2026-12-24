import Foundation
import AVFoundation
import XCTest
@testable import PalmTalk

final class Checks: XCTestCase {
    private let response = Data([0x0B, 1, 0, 2, 0, 0, 120])

    func testRemoteReturn() {
        let terminal = "com.apple.Terminal"
        XCTAssertTrue(Stage.idle.okSendsReturn(profile: .terminal, bundle: terminal))
        XCTAssertFalse(Stage.idle.okSendsReturn(profile: .terminal, bundle: "com.apple.TextEdit"))
        XCTAssertFalse(Stage.idle.okSendsReturn(profile: .editor, bundle: terminal))
        XCTAssertFalse(Stage.idle.okSendsReturn(profile: .codex, bundle: "com.openai.codex"))
        for stage in [Stage.listening, .recognizing, .preview, .sending] {
            XCTAssertFalse(stage.okSendsReturn(profile: .terminal, bundle: terminal))
        }
    }

    func testATVV() throws {
        let radio = ATVVProtocol()
        XCTAssertTrue(radio.decodeAudio(Data([1])) == nil)
        guard case .capabilities(let caps) = radio.parseControl(response) else { return XCTFail("Handshake") }
        try radio.acceptCapabilities(caps)
        XCTAssertTrue(radio.codec == .adpcm16k)
        let open = try radio.micOpenCommand()
        XCTAssertTrue(open == Data([0x0C, 0]))
        XCTAssertTrue(radio.parseControl(Data([8])) == .startSearch)
        XCTAssertTrue(radio.parseControl(Data([4, 0, 2, 9])) == .audioStart(reason: 0, codec: .adpcm16k, streamID: 9))
        radio.applyAudioSync(codec: .adpcm16k, sequence: 65535, predictor: 0, stepIndex: 0)
        let frame = radio.decodeAudio(Data([0x17]))
        XCTAssertTrue(frame?.sequence == 65535 && frame?.samples == [1, 12])
        XCTAssertTrue(radio.decodeAudio(Data(repeating: 0, count: 120))?.samples.count == 240)
        XCTAssertTrue(radio.parseControl(Data([0])) == .audioStop(reason: 0))
    }

    @MainActor func testCapture() {

        let bridge = Radio()
        var sessions: [[Int16]] = []
        bridge.begin = { true }
        bridge.finish = { sessions.append($0) }
        func control(_ bytes: [UInt8]) {
            bridge.receive(Data(bytes), from: ATVVProtocol.controlUUID)
        }
        control(Array(response))
        control([8])
        control([4, 0, 2, 9])
        bridge.receive(Data([0x17]), from: ATVVProtocol.rxUUID)
        control([0])
        control([0])
        XCTAssertTrue(sessions == [[1, 12]])
        control([8])
        bridge.receive(Data([0x77]), from: ATVVProtocol.rxUUID)
        bridge.cancel()
        control([0])
        XCTAssertTrue(sessions.count == 1)
        control([8])
        bridge.receive(Data([0x17]), from: ATVVProtocol.rxUUID)
        control([8])
        XCTAssertTrue(sessions == [[1, 12], [1, 12]])
        var failures = 0
        bridge.micFailed = { _ in failures += 1 }
        control([8])
        bridge.openTimedOut()
        control([0])
        control([8])
        control([0x0C, 0, 1])
        XCTAssertEqual(failures, 2)
        control([8])
        bridge.receive(Data([0x17]), from: ATVVProtocol.rxUUID)
        bridge.openTimedOut()
        control([0])
        XCTAssertEqual(sessions.count, 3)
        XCTAssertEqual(failures, 2)
    }

    func testWaveAndProfile() {

        let wave = Whisper.wave([-32768, 32767])
        XCTAssertTrue(wave.count == 48 && wave.prefix(4) == Data("RIFF".utf8))
        XCTAssertTrue(wave[24..<28] == Data([0x80, 0x3E, 0, 0]))
        XCTAssertTrue(wave.suffix(4) == Data([0, 128, 255, 127]))
        XCTAssertTrue(cleanTranscript("  Hello\nWorld!\r\u{1B}") == "Hello World!")
        XCTAssertTrue(!Profile.codex.accepts("com.apple.Terminal"))
        XCTAssertTrue(Profile.terminal.accepts("com.mitchellh.ghostty"))
        XCTAssertTrue(!Profile.terminal.accepts("com.apple.Safari"))
        XCTAssertEqual(cleanTranscript("one\r\ntwo\n\nthree"), "one two three")
    }

    func testMapping() {

        let original = KeyRemapper.Entry(src: 123, dst: 234)
        var entries = [original]
        let mapping = KeyRemapper(read: { [.init(serviceID: 2, entries: entries)] },
                                  write: { _, new in entries = new; return .written })
        XCTAssertTrue(mapping.install() && mapping.verify())
        XCTAssertTrue(mapping.restore() && entries == [original])
        entries = [KeyRemapper.entries[0]]
        XCTAssertTrue(!mapping.install() && entries.count == 1)
        // A previous process or external tool may own these entries.
        entries = KeyRemapper.entries
        XCTAssertFalse(mapping.install())
        XCTAssertTrue(mapping.restore())
        XCTAssertEqual(entries, KeyRemapper.entries)
        entries = []
        XCTAssertTrue(mapping.install())
        entries.append(original)
        XCTAssertTrue(mapping.restore())
        XCTAssertEqual(entries, [original])
    }

    func testLegacyAndSwappedCapabilities() throws {
        let old = ATVVProtocol()
        let caps = try XCTUnwrap(ATVVProtocol.parseCapabilities(Data([11, 0, 4, 0, 2, 0, 7, 0, 0])))
        try old.acceptCapabilities(caps)
        XCTAssertEqual(try old.micOpenCommand(), Data([12, 0, 2]))
        XCTAssertNil(old.decodeAudio(Data([1, 2])))
        let frame = try XCTUnwrap(old.decodeAudio(Data([0, 8, 0, 0, 1, 0, 0x17])))
        XCTAssertEqual(frame.sequence, 8)
        XCTAssertEqual(frame.samples, [1, 2, 13])
        let swapped = try XCTUnwrap(ATVVProtocol.parseCapabilities(Data([11, 1, 0, 0, 2, 0, 120])))
        XCTAssertEqual(swapped.selectedCodec, .adpcm16k)
        XCTAssertEqual(swapped.interactionModel, 0)
    }

    func testHidutilParser() throws {
        let text = """
        RegistryID Key Value
        0x12 UserKeyMapping (null)
        0xab UserKeyMapping (
            { HIDKeyboardModifierMappingSrc = 0x700000028; HIDKeyboardModifierMappingDst = 30064771184; }
        )
        """
        let matches = try XCTUnwrap(KeyRemapper.parseMappings(text))
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(matches.first?.entries, [])
        XCTAssertEqual(matches.last?.serviceID, 171)
        XCTAssertEqual(matches.last?.entries, [.init(src: 0x700000028, dst: 30064771184)])
        XCTAssertNil(KeyRemapper.parseMappings(text + " trailing garbage"))
        XCTAssertNil(KeyRemapper.parseMappings(text + "\n0x12 UserKeyMapping (null)"))
        XCTAssertEqual(KeyRemapper.parseMappings(""), [])
    }

    func testDisconnectPolicy() {
        let path = Stage.idle.next(.start).next(.release)
        XCTAssertEqual(path, .recognizing)
        XCTAssertEqual(path.next(.linkLost), .recognizing)
        let draft = path.next(.recognized)
        XCTAssertEqual(draft.next(.linkLost), .preview)
        XCTAssertEqual(draft.next(.start), .preview)
        XCTAssertEqual(draft.next(.confirm), .sending)
        XCTAssertEqual(draft.next(.confirm).next(.linkLost), .idle)
        XCTAssertEqual(Stage.listening.next(.linkLost), .idle)
        XCTAssertEqual(draft.next(.discard), .idle)
        XCTAssertEqual(Stage.idle.next(.recognized), .idle)
    }

    func testRemoteSelection() {
        let first = RemoteChoice(id: UUID(), name: "Xiaomi")
        let second = RemoteChoice(id: UUID(), name: "RC003")
        let renamed = RemoteChoice(id: first.id, name: "Desk")
        XCTAssertNil(RemoteChoice.preferred([first, second], saved: nil))
        XCTAssertEqual(RemoteChoice.preferred([first], saved: nil), first.id)
        XCTAssertEqual(RemoteChoice.preferred([renamed, second], saved: first.id), first.id)
        XCTAssertNil(RemoteChoice.preferred([second], saved: first.id))
    }

    func testLargeWhisperPipe() throws {
        let echo = Process()
        echo.executableURL = URL(fileURLWithPath: "/bin/cat")
        let input = Data(repeating: 17, count: 1_920_044)
        XCTAssertEqual(try WhisperJob().run(echo, input: input), input)
    }

    func testCancellation() throws {
        let job = WhisperJob()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["15"]
        let stopped = expectation(description: "Stopped child")
        DispatchQueue.global().async {
            do {
                _ = try job.run(process, input: Data())
                XCTFail("Job should have been cancelled")
            } catch is CancellationError {
                stopped.fulfill()
            } catch { XCTFail("Unexpected process error") }
        }
        let deadline = Date().addingTimeInterval(2)
        while !process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(process.isRunning)
        job.cancel()
        wait(for: [stopped], timeout: 3)
        XCTAssertFalse(process.isRunning)
        XCTAssertThrowsError(try job.run(Process(), input: Data()))
    }

    func testButtonReportAndArrayFallback() {
        var reader = RemoteInput()
        XCTAssertEqual(reader.element(usage: .max, value: 0x3e).first?.key, .voice)
        XCTAssertTrue(reader.report([1, 0x3e, 0, 0, 0, 0, 0]).isEmpty)
        XCTAssertEqual(reader.report([0, 0, 0, 0, 0, 0]).first?.isDown, false)
        XCTAssertEqual(reader.report([0, 0, 0x65, 0, 0, 0]).first?.key, .menu)
        XCTAssertTrue(reader.report([0, 0, 0x65, 0, 0, 0]).isEmpty)
        XCTAssertTrue(reader.report([0x65, 0]).isEmpty)
        XCTAssertEqual(reader.report([0, 0, 0, 0, 0, 0]).first?.key, .menu)
    }

    @MainActor func testVoiceKeyAndDelayedBluetoothRequest() {
        let bridge = Radio()
        var starts = 0
        var finished = 0
        var received = 0
        bridge.begin = { starts += 1; return true }
        bridge.finish = { _ in finished += 1 }
        bridge.progress = { received = $0 }
        bridge.receive(response, from: ATVVProtocol.controlUUID)
        bridge.openFromButton()
        bridge.receive(Data([8]), from: ATVVProtocol.controlUUID)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(finished, 0)
        bridge.receive(Data([0x17]), from: ATVVProtocol.rxUUID)
        XCTAssertEqual(received, 2)
        bridge.receive(Data([0]), from: ATVVProtocol.controlUUID)
        XCTAssertEqual(finished, 1)
        bridge.testMicrophone()
        bridge.receive(Data([8]), from: ATVVProtocol.controlUUID)
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(finished, 1)
        bridge.receive(Data([0]), from: ATVVProtocol.controlUUID)
        XCTAssertEqual(finished, 2)
    }

    func testTerminalTabNavigationDoesNotTypeArrows() {
        for profile in [Profile.terminal, .editor] {
            let left = NavigationAction(profile: profile, bundle: "com.apple.Terminal", next: false)
            let right = NavigationAction(profile: profile, bundle: "com.apple.Terminal", next: true)
            XCTAssertEqual(left, .terminalTab(next: false, appleTerminal: true))
            XCTAssertTrue(left.matches(title: "Show Previous Tab"))
            XCTAssertTrue(right.matches(title: "Show Next Tab"))
            XCTAssertFalse(right.matches(title: "New Tab"))
            XCTAssertFalse(left.matches(title: "Next Tab"))
        }
        let desktop = NavigationAction(profile: .codex, bundle: "com.openai.codex", next: true)
        XCTAssertTrue(desktop.matches(title: "Next Task"))
        XCTAssertFalse(desktop.matches(title: "Next Tab"))
    }

    func testADPCMHighStep() {
        var decoder = ADPCMDecoder()
        decoder.reset(predictor: 0, stepIndex: 80)
        XCTAssertEqual(decoder.decode([0x08]), [1911, 174])
    }

    func testRemoteAudioPreparation() {
        XCTAssertTrue(RemoteAudio.prepare([]).isEmpty)
        XCTAssertTrue(RemoteAudio.prepare([1234, 1234, 1234]).isEmpty)
        XCTAssertEqual(RemoteAudio.prepare([1000, 1200]), [-1200, 1200])
        XCTAssertEqual(RemoteAudio.prepare([-30000, 30000]), [-26000, 26000])
    }

    func testSpeechAudioFormats() throws {
        let samples: [Int16] = [8192, -8192]
        let fp = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let floatBuffer = try RemoteAudio.buffer(samples, format: fp)
        XCTAssertEqual(floatBuffer.frameLength, 5602)
        XCTAssertEqual(floatBuffer.floatChannelData?[0][0], 0.25)
        XCTAssertEqual(floatBuffer.floatChannelData?[0][1], -0.25)
        XCTAssertEqual(floatBuffer.floatChannelData?[0][2], 0)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 32000,
                                                 channels: 1, interleaved: false))
        let buffer = try RemoteAudio.buffer(samples, format: format)
        XCTAssertEqual(buffer.frameLength, 11204)
        XCTAssertEqual(buffer.int16ChannelData?[0][0], 8192)
        XCTAssertEqual(buffer.int16ChannelData?[0][1], 0)
        XCTAssertEqual(buffer.int16ChannelData?[0][2], -8192)
        XCTAssertEqual(buffer.int16ChannelData?[0][4], 0)
    }

    func testTerminalLineActions() {
        let up = NavigationAction.terminalLine(up: true)
        let down = NavigationAction.terminalLine(up: false)
        XCTAssertTrue(up.matches(title: "Line Up"))
        XCTAssertTrue(down.matches(title: "Line Down"))
        XCTAssertTrue(up.matches(title: "上一行"))
        XCTAssertTrue(down.matches(title: "下一行"))
        XCTAssertFalse(up.matches(title: "Line Down"))
        XCTAssertFalse(down.matches(title: "Page Down"))
        XCTAssertFalse(up.matches(title: "Clear Scrollback"))
    }
}
