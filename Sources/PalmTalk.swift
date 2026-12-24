import SwiftUI
import AppKit

private let accent = Color(red: 0.09, green: 0.51, blue: 0.48)

struct SettingsView: View {
    @ObservedObject var controller: Controller
    @State private var shortcuts = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "waveform")
                    .font(.system(size: 23, weight: .medium))
                    .frame(width: 44, height: 44)
                    .foregroundStyle(.white)
                    .background(accent.gradient, in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 3) {
                    Text("PalmTalk").font(.title2.bold())
                    Text("Xiaomi Remote 2 Pro").foregroundStyle(.secondary)
                }
                Spacer()
                Circle().fill(controller.buttonsReady && controller.status == "Connected" ? accent : .secondary)
                    .frame(width: 9, height: 9)
            }
            VStack(alignment: .leading, spacing: 8) {
                if controller.stopping {
                    Text("Restoring remote buttons…")
                } else if controller.paused {
                    Text("Paused · press Power to resume")
                } else {
                    if let name = controller.remoteName {
                        Label(name, systemImage: "checkmark.circle.fill")
                            .fontWeight(.medium).foregroundStyle(accent)
                    } else {
                        Text("Wake your remote or check Bluetooth settings.")
                        Button("Bluetooth settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings")!)
                        }.buttonStyle(.link)
                    }
                    if controller.running {
                        LabeledContent("Voice", value: controller.status)
                        LabeledContent("Buttons", value: controller.buttonStatus)
                        LabeledContent("Last button", value: controller.lastButton)
                        LabeledContent("Audio", value: controller.audioStatus)
                        if controller.status == "Connected" {
                            if controller.testingMic {
                                Button("End test") { controller.discard() }
                            } else if controller.stage == .idle {
                                Button("Test microphone · 5 sec") { controller.testMicrophone() }
                            }
                        }
                        if !controller.inputAllowed {
                            Text("Enable Input Monitoring and reopen PalmTalk. Until then, macOS sends arrows to the active app.")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !controller.message.isEmpty {
                            Text(controller.message).fixedSize(horizontal: false, vertical: true)
                        } else if controller.status == "Allow Bluetooth in System Settings" {
                            Button("Allow Bluetooth…") { controller.privacy("Bluetooth") }.buttonStyle(.link)
                        } else if !controller.accessAllowed {
                            Text("Allow Accessibility below for remote buttons.")
                        } else if controller.buttonStatus == "Mapping unavailable" {
                            Text("Quit other remote apps and reconnect the remote to restore its keys.")
                        } else if controller.buttonsReady && controller.status == "Connected" {
                            Text(controller.engine == .apple && !controller.speechAllowed
                                 ? "Allow Speech Recognition below for dictation."
                                 : "Hold the voice key and release to review.")
                        }
                    } else if !controller.message.isEmpty {
                        Text(controller.message)
                    } else {
                        Text("Click Connect remote to start voice and button controls.")
                    }
                }
            }
            .font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(12)
            .background(accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 11))

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow {
                    Text("Remote")
                    Picker("Remote", selection: Binding(get: { controller.selectedRemote },
                                                        set: { id in controller.selectRemote(id) })) {
                        Text("Automatic").tag(UUID?.none)
                        if let id = controller.selectedRemote, !controller.remotes.contains(where: { $0.id == id }) {
                            Text("Saved remote").tag(Optional(id))
                        }
                        ForEach(controller.remotes) { choice in
                            Text("\(choice.name) · \(choice.id.uuidString.prefix(4))").tag(Optional(choice.id))
                        }
                    }.labelsHidden()
                }
                GridRow {
                    Text("Profile")
                    Picker("Profile", selection: $controller.profile) {
                        ForEach(Profile.allCases, id: \.self) { Text($0 == .terminal ? "Terminal · Codex / Claude" : $0.rawValue) }
                    }.labelsHidden()
                }
                GridRow {
                    Text("Recognition")
                    Picker("Recognition", selection: $controller.engine) {
                        ForEach(SpeechEngine.allCases, id: \.self) { Text($0 == .whisper ? Whisper.backend : $0.rawValue) }
                    }.labelsHidden()
                }
                GridRow {
                    Text("Language")
                    Picker("Language", selection: $controller.locale) {
                        Text("English (US)").tag("en-US")
                        Text("English (UK)").tag("en-GB")
                        Text("English (Singapore)").tag("en-SG")
                        Text("Mandarin").tag("zh-CN")
                        Text("Cantonese").tag("zh-HK")
                        Text("Japanese").tag("ja-JP")
                    }.labelsHidden()
                }
            }.disabled(controller.stage != .idle || controller.modelStatus == .downloading)
            if controller.engine == .apple {
                switch controller.modelStatus {
                case .ready: Label("On-device model installed", systemImage: "checkmark.circle").foregroundStyle(accent)
                case .checking: Text("Checking language model…")
                case .downloading: Text("Installing Apple language model…")
                case .legacy: Text("Using on-device Dictation").foregroundStyle(.secondary)
                case .installable, .failed:
                    Button("Install Apple language model") {
                        Task { await controller.checkSpeechModel(install: true) }
                    }
                    if case .failed(let problem) = controller.modelStatus {
                        Text(problem).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let issue = controller.recognitionIssue, controller.message.isEmpty {
                Text(issue).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if controller.engine == .whisper && !Whisper.installed {
                Text("Run setup-whisper.sh to enable local Whisper.").foregroundStyle(.orange)
            }
            Text(controller.testingMic ? "Test only · Back closes the preview without inserting text." :
                 controller.profile == .terminal ? "OK inserts a preview. When idle, OK presses Return and can run a command." :
                 controller.profile == .codex ? "OK sends to an empty, focused Codex prompt." : "OK inserts text. Press Return in the target app to send.")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            VStack(spacing: 9) {
                permission("Input Monitoring", granted: controller.inputAllowed) {
                    if !CGRequestListenEventAccess() { controller.privacy("ListenEvent") }
                }
                permission("Accessibility", granted: controller.accessAllowed) {
                    controller.privacy("Accessibility")
                }
                if controller.engine == .apple {
                    permission("Speech Recognition", granted: controller.speechAllowed) { controller.requestSpeech() }
                }
            }
            DisclosureGroup("Remote controls", isExpanded: $shortcuts) {
                VStack(spacing: 5) {
                    LabeledContent("OK / Back", value: controller.profile == .terminal ? "Insert or Return / Back" : "Confirm / Discard")
                    LabeledContent("Up / Down", value: "Scroll · hold to repeat")
                    LabeledContent("Left / Right", value: "Previous / Next task or tab")
                    LabeledContent("Home", value: "Focus agent")
                    LabeledContent("Menu / TV", value: "Change profile")
                    LabeledContent("Power", value: "Pause / Resume")
                    LabeledContent("Volume + / −", value: "System volume")
                }.font(.callout).padding(.top, 6)
            }
            HStack {
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.plain)
                Spacer()
                if controller.running {
                    Button("Disconnect") { controller.stop() }
                } else {
                    Button("Connect remote") { controller.connect() }
                        .buttonStyle(.borderedProminent).tint(accent)
                        .disabled(controller.stopping)
                }
            }
        }
        .padding(20).frame(width: 360)
        .onAppear { controller.permissions() }
        .task(id: controller.locale + controller.engine.rawValue) { await controller.checkSpeechModel() }
    }

    private func permission(_ title: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title)
            Spacer()
            if granted {
                Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(accent).font(.caption)
            } else { Button("Allow…", action: action).controlSize(.small) }
        }
    }
}

struct Review: View {
    @ObservedObject var controller: Controller

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: controller.stage == .listening ? "mic.fill" : "waveform")
                    .foregroundStyle(accent)
                Text(controller.message).font(.headline)
                Spacer()
                Text(controller.targetName).font(.callout).foregroundStyle(.secondary)
            }
            if controller.stage == .preview {
                ScrollView {
                    Text(controller.transcript).font(.system(size: 17)).lineSpacing(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 120)
                Divider()
                HStack {
                    Button("Discard · Back") { controller.discard() }
                    Spacer()
                    if controller.canConfirm {
                        Button(controller.profile == .codex ? "Send · OK" : "Insert · OK") { controller.confirm() }
                            .buttonStyle(.borderedProminent).tint(accent)
                    }
                }
            }
        }
        .padding(18).frame(width: 480)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 17))
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var permissionTimer: Timer?
    private var wantsPanel = false
    private let controller = Controller()
    private var item: NSStatusItem!
    private let settingsWindow = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 360, height: 520),
        styleMask: [.titled, .closable, .miniaturizable],
        backing: .buffered, defer: false
    )
    private let panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                                backing: .buffered, defer: false)

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "PalmTalk")
        item.button?.target = self
        item.button?.action = #selector(showSettings)
        item.button?.toolTip = "Open PalmTalk"
        let settings = NSHostingController(rootView: SettingsView(controller: controller))
        settings.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
        settingsWindow.title = "PalmTalk"
        settingsWindow.isReleasedWhenClosed = false
        settingsWindow.delegate = self
        settingsWindow.contentViewController = settings
        settingsWindow.setContentSize(settings.view.fittingSize)
        settingsWindow.center()
        let menu = NSMenu()
        let appMenu = NSMenu(title: "PalmTalk")
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        appItem.submenu = appMenu
        let open = appMenu.addItem(withTitle: "Show PalmTalk", action: #selector(showSettings), keyEquivalent: ",")
        open.target = self
        appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit PalmTalk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = menu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: Review(controller: controller))
        controller.present = { [weak self] visible in
            guard let self else { return }
            wantsPanel = visible
            if visible {
                DispatchQueue.main.async { [weak self] in self?.layoutReview() }
            } else { panel.orderOut(nil) }
        }
        showSettings()
    }

    private func layoutReview() {
        guard wantsPanel, let content = panel.contentView,
              let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        content.layoutSubtreeIfNeeded()
        let area = screen.visibleFrame
        let size = content.fittingSize
        let width = min(max(480, size.width), area.width)
        let minimum: CGFloat = controller.stage == .preview ? 252 : 85
        let height = min(max(minimum, size.height), area.height - 64)
        panel.setFrame(NSRect(x: area.midX - width / 2, y: area.minY + 64,
                              width: width, height: height), display: true)
        panel.orderFrontRegardless()
    }

    @objc private func showSettings() {
        if settingsWindow.isMiniaturized { settingsWindow.deminiaturize(nil) }
        settingsWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        controller.permissions()
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.controller.permissions() }
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        permissionTimer?.invalidate()
        permissionTimer = nil
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await controller.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
enum PalmTalk {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}
