import AppKit
import Speech
import os

enum Stage: Equatable {
    case idle, listening, recognizing, preview, sending

    func okSendsReturn(profile: Profile, bundle: String) -> Bool {
        self == .idle && profile == .terminal && profile.accepts(bundle)
    }

    enum Event { case start, release, recognized, confirm, linkLost, discard }

    func next(_ event: Event) -> Stage {
        switch (self, event) {
        case (_, .discard), (.listening, .linkLost), (.sending, .linkLost): .idle
        case (.idle, .start): .listening
        case (.listening, .release): .recognizing
        case (.recognizing, .recognized): .preview
        case (.preview, .confirm): .sending
        default: self
        }
    }
}

@MainActor
final class Controller: ObservableObject, @preconcurrency HIDEngineDelegate {
    @Published var profile = Profile(rawValue: UserDefaults.standard.string(forKey: "profile") ?? "") ?? .codex {
        didSet { UserDefaults.standard.set(profile.rawValue, forKey: "profile") }
    }
    @Published var engine = SpeechEngine(rawValue: UserDefaults.standard.string(forKey: "engine") ?? "") ?? (Whisper.installed ? .whisper : .apple) {
        didSet { UserDefaults.standard.set(engine.rawValue, forKey: "engine") }
    }
    @Published var locale = UserDefaults.standard.string(forKey: "locale") ?? "en-US" {
        didSet { UserDefaults.standard.set(locale, forKey: "locale") }
    }
    @Published private(set) var modelStatus = LocalModelStatus.checking
    @Published private(set) var recognitionIssue: String?
    @Published private(set) var running = false
    @Published private(set) var stage = Stage.idle
    @Published private(set) var paused = false
    @Published private(set) var status = "Off"
    @Published private(set) var remoteName = RemoteIdentity.connectedName()
    @Published private(set) var lastButton = "None yet"
    @Published private(set) var audioStatus = "Waiting for voice"
    private var buttonCount = 0
    @Published private(set) var testingMic = false
    @Published private(set) var buttonStatus = "Off"
    private var monitoring = false
    @Published private(set) var message = ""
    @Published private(set) var transcript = ""
    @Published private(set) var targetName = ""
    @Published private(set) var buttonsReady = false
    @Published var inputAllowed = CGPreflightListenEventAccess()
    @Published var accessAllowed = AXIsProcessTrusted()
    @Published var speechAllowed = SFSpeechRecognizer.authorizationStatus() == .authorized
    @Published private(set) var remotes = [RemoteChoice]()
    @Published private(set) var selectedRemote = UserDefaults.standard.string(forKey: "remoteID").flatMap(UUID.init)
    @Published private(set) var stopping = false
    var present: (Bool) -> Void = { _ in }
    private let radio = Radio()
    private let recognition = Recognition()
    private let mapping = MappingService()
    private var refresh: Task<Void, Never>?
    private var activation: Task<Void, Never>?
    private var focusRetry: Task<Void, Never>?
    private var volumeRepeat: Task<Void, Never>?
    private lazy var hid = HIDEngine(delegate: self)
    private var pressed = Set<RemoteKey>()
    private var destination: Destination?
    private var lastApps = [Profile: NSRunningApplication]()
    private var refreshTimer: Timer?
    private var dismissal: Task<Void, Never>?
    private var delivery: Task<Void, Never>?
    private var scroll: Timer?

    init() {
        radio.status = { [weak self] in self?.status = $0 }
        radio.progress = { [weak self] samples in
            self?.audioStatus = String(format: "%.2f s received", Double(samples) / 16000)
        }
        radio.begin = { [weak self] in self?.begin() ?? false }
        radio.finish = { [weak self] in self?.recognize($0) }
        radio.selected = selectedRemote
        radio.choices = { [weak self] in self?.remotes = $0 }
        radio.connected = { [weak self] id in self?.remember(id) }
        radio.lost = { [weak self] in self?.linkLost() }
        radio.micFailed = { [weak self] message in
            guard let self, stage == .listening else { return }
            audioStatus = "No audio received"
            discard()
            show(message, seconds: 4)
        }
        hid.onDevicesChanged = { [weak self] in
            guard let self else { return }
            releaseButtons()
            linkLost()
            buttonsReady = false
            remoteName = RemoteIdentity.connectedName()
            refreshButtons()
        }
    }

    private func remember(_ id: UUID?) {
        selectedRemote = id
        radio.selected = id
        UserDefaults.standard.set(id?.uuidString, forKey: "remoteID")
    }

    func selectRemote(_ id: UUID?) {
        guard stage == .idle, !stopping else { return }
        remember(id)
        radio.select(id)
    }

    private func linkLost() {
        guard stage.next(.linkLost) != stage else { return }
        let interruptedSend = stage == .sending
        discard()
        if interruptedSend { show("Delivery interrupted. Check the target for partial text.", seconds: 5) }
    }

    private func releaseButtons() {
        Destination.cancelNavigation()
        pressed.removeAll()
        scroll?.invalidate()
        volumeRepeat?.cancel()
    }

    func permissions() {
        remoteName = RemoteIdentity.connectedName()
        accessAllowed = AXIsProcessTrusted()
        inputAllowed = CGPreflightListenEventAccess()
        speechAllowed = SFSpeechRecognizer.authorizationStatus() == .authorized
        guard running else { return }
        if !inputAllowed || !accessAllowed {
            buttonStatus = inputAllowed ? "Needs Accessibility" : "Needs Input Monitoring"
            if monitoring {
                monitoring = false
                refreshTimer?.invalidate()
                refresh?.cancel()
                buttonsReady = false
                releaseButtons()
                hid.stop()
                Task { _ = await mapping.restore() }
            }
        } else if !monitoring { startMonitoring() }
    }

    func checkSpeechModel(install: Bool = false) async {
        guard engine == .apple else { return }
        guard #available(macOS 26, *) else { modelStatus = .legacy; return }
        let language = locale
        modelStatus = install ? .downloading : .checking
        let result = await LocalSpeech.check(language, install: install)
        guard !Task.isCancelled, locale == language else { return }
        modelStatus = result
        if result == .ready { recognitionIssue = nil }
    }

    func requestSpeech() {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            SFSpeechRecognizer.requestAuthorization { @Sendable [weak self] _ in
                Task { @MainActor in self?.permissions() }
            }
        } else { privacy("SpeechRecognition") }
    }

    func privacy(_ key: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + key) {
            NSWorkspace.shared.open(url)
        }
    }

    func connect() {
        permissions()
        guard !running, !stopping else { return }
        running = true
        paused = false
        message = ""
        buttonCount = 0
        lastButton = "None yet"
        audioStatus = "Waiting for voice"
        radio.start()
        buttonStatus = inputAllowed ? "Needs Accessibility" : "Needs Input Monitoring"
        if inputAllowed && accessAllowed { startMonitoring() }
    }

    private func startMonitoring() {
        buttonStatus = "Checking…"
        guard hid.start() else {
            buttonStatus = "Reopen PalmTalk to enable input"
            return
        }
        monitoring = true
        refreshButtons()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshButtons() }
        }
    }

    private func refreshButtons() {
        guard running, monitoring else { return }
        refresh?.cancel()
        refresh = Task {
            guard !Task.isCancelled else { return }
            let valid = await mapping.refresh(connected: hid.hasDevice)
            guard running, !Task.isCancelled else { return }
            if buttonsReady && !valid {
                releaseButtons()
                linkLost()
            }
            buttonsReady = valid
            if valid {
                buttonStatus = "Ready"
            } else {
                buttonStatus = hid.hasDevice ? "Mapping unavailable" : "Waiting for input"
            }
        }
    }

    private var cleanup: Task<Void, Never>?

    func stop() {
        guard !stopping else { return }
        stopping = true
        running = false
        paused = false
        activation?.cancel()
        Destination.cancelNavigation()
        refresh?.cancel()
        refreshTimer?.invalidate()
        releaseButtons()
        discard()
        buttonsReady = false
        monitoring = false
        buttonStatus = "Off"
        hid.stop()
        radio.stop()
        cleanup = Task {
            if !(await mapping.restore()) {
                message = "Reconnect the remote to restore its original buttons."
            }
            stopping = false
        }
    }

    func shutdown() async {
        stop()
        await cleanup?.value
    }

    private func show(_ text: String, seconds: Int = 0) {
        dismissal?.cancel()
        message = text
        present(true)
        if seconds > 0 {
            dismissal = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                if !Task.isCancelled { self?.discard() }
            }
        }
    }

    func discard() {
        dismissal?.cancel()
        delivery?.cancel()
        focusRetry?.cancel()
        radio.cancel()
        recognition.cancel()
        stage = stage.next(.discard)
        transcript = ""
        testingMic = false
        message = ""
        destination = nil
        targetName = ""
        present(false)
    }

    func testMicrophone() {
        guard running, !paused, stage == .idle, status == "Connected" else { return }
        testingMic = true
        radio.testMicrophone()
        if stage != .listening { testingMic = false }
    }

    private func begin() -> Bool {
        guard running, !paused, stage == .idle else { return false }
        activation?.cancel()
        Destination.cancelNavigation()
        recognitionIssue = nil
        permissions()
        guard engine != .apple || speechAllowed else { show("Allow Speech Recognition in PalmTalk.", seconds: 4); return false }
        guard engine != .whisper || Whisper.installed else { show(RecognitionFailure.missing.rawValue, seconds: 5); return false }
        destination = testingMic || !buttonsReady ? nil : Destination.capture(profile)
        if let destination { lastApps[profile] = destination.app }
        if buttonsReady, !testingMic, destination == nil, profile == .codex, let pin = Destination.codexWindow() {
            focusRetry = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard let self, !Task.isCancelled, stage == .listening || stage == .recognizing,
                      let retry = Destination.capture(.codex), pin.matches(retry) else { return }
                destination = retry
                targetName = retry.name
            }
        }
        targetName = destination?.name ?? "Preview only"
        audioStatus = "Opening microphone…"
        stage = stage.next(.start)
        show(testingMic ? "Microphone test · speak for five seconds" : "Listening…")
        return true
    }

    private func recognize(_ audio: [Int16]) {
        guard stage == .listening else { return }
        let peak = audio.reduce(0) { max($0, abs(Int($1))) }
        let db = 20 * log10(Double(max(1, peak)) / 32768)
        audioStatus = String(format: "%.2f s · %.0f dBFS peak", Double(audio.count) / 16000, db)
        let prepared = RemoteAudio.prepare(audio)
        guard audio.count >= 4000, !prepared.isEmpty else {
            discard()
            recognitionIssue = audio.count < 4000 ? "Hold the voice button for a longer phrase." : "Audio was too quiet. Speak closer to the remote."
            show(recognitionIssue ?? "No speech detected", seconds: 4)
            return
        }
        stage = stage.next(.release)
        show("Transcribing locally…")
        recognition.transcribe(prepared, engine: engine, locale: locale) { [weak self] text, error in
            guard let self, stage == .recognizing else { return }
            let cleaned = cleanTranscript(text ?? "")
            if cleaned.isEmpty {
                discard()
                recognitionIssue = error ?? "No speech detected"
                show(recognitionIssue ?? "No speech detected", seconds: 5)
                return
            }
            transcript = cleaned
            stage = stage.next(.recognized)
            if testingMic {
                show("Test complete · press Back to resume controls", seconds: 30)
            } else if !buttonsReady {
                show("Preview only · enable button permissions to insert", seconds: 30)
            } else {
                show(destination == nil ? "Focus a supported field before recording again." : "Review your prompt", seconds: 90)
            }
        }
    }

    var canConfirm: Bool { stage == .preview && destination != nil }

    func confirm() {
        guard canConfirm, let destination else { return }
        guard destination.stillFocused else {
            show("Return to the original field, then press OK.", seconds: 60)
            return
        }
        dismissal?.cancel()
        stage = stage.next(.confirm)
        show(profile == .codex ? "Checking the Codex prompt…" : "Inserting text…")
        delivery = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let inserted = await destination.insert(transcript)
            guard !Task.isCancelled else { return }
            guard inserted else {
                discard()
                show(destination.failureMessage, seconds: 5)
                return
            }
            guard profile == .codex else { discard(); return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let sent = destination.sendIfVerified(transcript)
            discard()
            if !sent {
                Diagnostics.log.warning("Codex draft verification failed")
                show("Check the Codex draft. Return was withheld.", seconds: 5)
            }
        }
    }

    func hidLog(_ message: String) {
        Diagnostics.log.info("HID: \(message, privacy: .public)")
    }

    private func adjustVolume(_ key: RemoteKey) {
        volumeRepeat?.cancel()
        Destination.volume(up: key == .volUp)
        volumeRepeat = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(430))
            for _ in 0..<16 {
                guard let self, !Task.isCancelled, !paused, pressed.contains(key) else { return }
                Destination.volume(up: key == .volUp)
                try? await Task.sleep(for: .milliseconds(125))
            }
        }
    }

    private func focusAgent() {
        if let front = NSWorkspace.shared.frontmostApplication,
           profile.accepts(front.bundleIdentifier ?? "") {
            lastApps[profile] = front
            return
        }
        let target = profile == .codex
            ? NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").first
            : lastApps[profile]
        guard let target, !target.isTerminated, let url = target.bundleURL else {
            show("Open and focus the target app first.", seconds: 3)
            return
        }
        activation?.cancel()
        activation = Task {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: config)
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled, !target.isActive, stage == .idle {
                show("Couldn’t activate the target app.", seconds: 3)
            }
        }
    }

    func hidButton(_ event: ButtonEvent) {
        let key = event.key
        if event.isDown {
            buttonCount += 1
            lastButton = "\(key.rawValue) · \(buttonCount)"
        }
        if key == .voice {
            if running && !paused && buttonsReady { radio.voiceButton(down: event.isDown) }
            return
        }
        if !event.isDown {
            pressed.remove(key)
            if key == .volUp || key == .volDown { volumeRepeat?.cancel() }
            if key == .up || key == .down { scroll?.invalidate() }
            return
        }
        guard running, buttonsReady, pressed.insert(key).inserted else { return }
        if key == .power {
            discard()
            Destination.cancelNavigation()
            activation?.cancel()
            paused.toggle()
            show(paused ? "Controller paused" : "Controller ready", seconds: 2)
            return
        }
        guard !paused else { return }
        if key == .volUp || key == .volDown { adjustVolume(key); return }
        if stage != .idle {
            if key == .back { discard() }
            if key == .ok { confirm() }
            return
        }
        let app = NSWorkspace.shared.frontmostApplication
        switch key {
        case .ok:
            guard profile == .terminal else { return }
            guard let app, stage.okSendsReturn(profile: profile, bundle: app.bundleIdentifier ?? ""),
                  AXIsProcessTrusted() else {
                show("Focus a supported terminal and check Accessibility access.", seconds: 3)
                return
            }
            Destination.cancelNavigation()
            Destination.key(36, app: app)
        case .home: focusAgent()
        case .menu, .tv:
            Destination.cancelNavigation()
            activation?.cancel()
            let profiles = Profile.allCases
            let index = profiles.firstIndex(of: profile) ?? 0
            profile = profiles[(index + 1) % profiles.count]
            show(profile.target, seconds: 2)
        case .up, .down, .left, .right, .back:
            guard let app, profile.accepts(app.bundleIdentifier ?? ""), AXIsProcessTrusted() else {
                show("Focus \(profile.target) to use these controls.", seconds: 3)
                return
            }
            if key == .back {
                Destination.key(53, app: app)
            } else if key == .left || key == .right {
                Destination.navigate(profile, next: key == .right, app: app) { [weak self] in
                    guard let self, !Task.isCancelled, running, stage == .idle, app.isActive else { return }
                    show(profile == .codex ? "No other Codex task available." : "Tab command unavailable. Check the Window menu and app access.", seconds: 4)
                }
            } else {
                startScrolling(up: key == .up, app: app)
            }
        default: break
        }
    }

    private func startScrolling(up: Bool, app: NSRunningApplication) {
        scroll?.invalidate()
        if app.bundleIdentifier == "com.apple.Terminal" {
            let direction: RemoteKey = up ? .up : .down
            Destination.scrollTerminal(up: up, app: app) { [weak self] in
                guard let self else { return false }
                return running && !paused && buttonsReady && stage == .idle && pressed.contains(direction)
            } unavailable: { [weak self] in
                guard let self, !Task.isCancelled, running, stage == .idle, app.isActive else { return }
                show("Terminal scroll unavailable. Check that this tab has scrollback.", seconds: 3)
            }
            return
        }
        let point = Destination.scrollPoint(app)
        let tick = { @MainActor in
            let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                    wheel1: up ? 90 : -90, wheel2: 0, wheel3: 0)
            if let point { event?.location = point }
            event?.postToPid(app.processIdentifier)
        }
        tick()
        let until = Date().addingTimeInterval(5)
        scroll = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
            let keepScrolling = MainActor.assumeIsolated {
                guard let self, self.running, !self.paused, self.stage == .idle, app.isActive, Date() < until else {
                    return false
                }
                tick()
                return true
            }
            if !keepScrolling { timer.invalidate() }
        }
    }
}
