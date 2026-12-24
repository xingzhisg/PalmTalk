import AppKit
import ApplicationServices

enum Profile: String, CaseIterable {
    case codex = "Codex"
    case terminal = "Claude Code"
    case editor = "Other apps"

    var target: String {
        switch self {
        case .codex: "Codex prompt"
        case .terminal: "Terminal"
        case .editor: "Focused text field · insert only"
        }
    }

    func accepts(_ bundle: String) -> Bool {
        switch self {
        case .codex: return bundle == "com.openai.codex"
        case .terminal: return ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
                                "net.kovidgoyal.kitty", "org.alacritty"].contains(bundle)
        case .editor: return bundle != Bundle.main.bundleIdentifier
        }
    }
}

func cleanTranscript(_ text: String) -> String {
    text.components(separatedBy: CharacterSet.controlCharacters.union(.whitespacesAndNewlines))
        .filter { !$0.isEmpty }.joined(separator: " ")
}

private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

private func child(_ element: AXUIElement, _ name: String) -> AXUIElement? {
    guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}

@MainActor
struct Destination {
    let app: NSRunningApplication
    let profile: Profile
    let field: AXUIElement
    let window: AXUIElement
    let title: String
    var name: String { app.localizedName ?? profile.rawValue }

    struct WindowPin {
        let pid: pid_t
        let window: AXUIElement
        let title: String

        @MainActor func matches(_ target: Destination) -> Bool {
            target.app.processIdentifier == pid && CFEqual(target.window, window) && title == target.title
        }
    }

    static func codexWindow() -> WindowPin? {
        guard let app = NSWorkspace.shared.frontmostApplication, Profile.codex.accepts(app.bundleIdentifier ?? ""),
              let window = child(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute)
        else { return nil }
        return WindowPin(pid: app.processIdentifier, window: window, title: attribute(window, kAXTitleAttribute) as? String ?? "")
    }

    static func scrollPoint(_ app: NSRunningApplication) -> CGPoint? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = child(root, kAXFocusedWindowAttribute),
              let position = attribute(window, kAXPositionAttribute),
              let size = attribute(window, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        return CGPoint(x: origin.x + dimensions.width * 0.6, y: origin.y + dimensions.height * 0.5)
    }

    static func capture(_ profile: Profile) -> Destination? {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              profile.accepts(app.bundleIdentifier ?? "") else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        if profile == .codex {
            AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        guard let window = child(root, kAXFocusedWindowAttribute),
              let field = child(root, kAXFocusedUIElementAttribute),
              let role = attribute(field, kAXRoleAttribute) as? String,
              attribute(field, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              attribute(field, kAXEnabledAttribute) as? Bool != false else { return nil }
        if profile != .terminal && ![kAXTextAreaRole, kAXTextFieldRole].contains(role) { return nil }
        if profile == .codex && role != kAXTextAreaRole { return nil }
        return Destination(app: app, profile: profile, field: field, window: window,
                           title: attribute(window, kAXTitleAttribute) as? String ?? "")
    }

    var stillFocused: Bool {
        guard let now = Self.capture(profile) else { return false }
        return app.processIdentifier == now.app.processIdentifier && CFEqual(field, now.field)
            && CFEqual(window, now.window) && title == now.title
    }

    var value: String? { attribute(field, kAXValueAttribute) as? String }

    var failureMessage: String {
        switch profile {
        case .terminal: "Insertion interrupted. Check the terminal for partial text."
        case .editor: "The focused field didn’t accept text. Check the selection and permissions."
        case .codex: "Check the focused Codex prompt and clear any existing draft."
        }
    }

    // All text is a single line. Insertion never sends Return. Idle OK is a separate action.
    func insert(_ text: String) async -> Bool {
        guard !text.isEmpty, stillFocused else { return false }
        if profile == .codex, value?.isEmpty != true { return false }
        if profile != .terminal {
            let result = AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString)
            if result == .success { return true }
            if profile == .codex {
                return AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString) == .success
            }
            return false
        }
        guard text.allSatisfy({ $0.utf16.count <= 20 }) else { return false }
        for (index, character) in text.enumerated() {
            if index % 12 == 0 && !stillFocused { return false }
            let units = Array(character.utf16)
            guard !Task.isCancelled, app.isActive,
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return false }
            down.flags = []
            up.flags = []
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            down.postToPid(app.processIdentifier)
            up.postToPid(app.processIdentifier)
            try? await Task.sleep(for: .milliseconds(6))
        }
        return true
    }

    func sendIfVerified(_ text: String) -> Bool {
        guard profile == .codex, stillFocused, value == text, !text.isEmpty else { return false }
        Self.key(36, app: app)
        return true
    }

    static func key(_ code: CGKeyCode, flags: CGEventFlags = [], app: NSRunningApplication) {
        guard app.isActive else { return }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            event?.flags = flags
            event?.postToPid(app.processIdentifier)
        }
    }

    private static var navigation: Task<Void, Never>?

    static func cancelNavigation() {
        navigation?.cancel()
    }

    static func navigate(_ profile: Profile, next: Bool, app: NSRunningApplication,
                         unavailable: @escaping @MainActor @Sendable () -> Void) {
        navigation?.cancel()
        let pid = app.processIdentifier
        let action = NavigationAction(profile: profile, bundle: app.bundleIdentifier ?? "", next: next)
        if case .editorShortcut = action {
            key(next ? 124 : 123, flags: [.maskCommand, .maskShift], app: app)
            return
        }
        navigation = Task.detached(priority: .userInitiated) {
            if !(await pressMenuItem(pid, action: action)), !Task.isCancelled {
                await unavailable()
            }
        }
    }

    static func scrollTerminal(up: Bool, app: NSRunningApplication,
                               held: @escaping @MainActor @Sendable () -> Bool,
                               unavailable: @escaping @MainActor @Sendable () -> Void) {
        navigation?.cancel()
        let pid = app.processIdentifier
        navigation = Task.detached(priority: .userInitiated) {
            let success = await pressMenuItem(pid, action: .terminalLine(up: up), held: held)
            if !success, !Task.isCancelled { await unavailable() }
        }
    }

    nonisolated private static func pressMenuItem(_ pid: pid_t, action: NavigationAction,
        held: (@MainActor @Sendable () -> Bool)? = nil) async -> Bool {
        guard let menu = child(AXUIElementCreateApplication(pid), kAXMenuBarAttribute) else { return false }
        var pending = [menu]
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while !Task.isCancelled && ContinuousClock.now < deadline {
            guard let item = pending.popLast() else { return false }
            let title = attribute(item, kAXTitleAttribute) as? String ?? ""
            if action.matches(title: title, item: item),
               attribute(item, kAXRoleAttribute) as? String == kAXMenuItemRole,
               attribute(item, kAXEnabledAttribute) as? Bool == true,
               NSRunningApplication(processIdentifier: pid)?.isActive == true,
               !Task.isCancelled, ContinuousClock.now < deadline {
                guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else { return false }
                // Reuse the resolved menu item for this hold. A quick tap always
                // performs its initial step, even if lookup outlasts the press.
                if let held {
                    for index in 0..<44 {
                        try? await Task.sleep(for: .milliseconds(index == 0 ? 320 : 105))
                        guard !Task.isCancelled, await held(), !Task.isCancelled,
                              attribute(item, kAXEnabledAttribute) as? Bool == true,
                              NSRunningApplication(processIdentifier: pid)?.isActive == true,
                              AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                        else { break }
                    }
                }
                return true
            }
            pending += attribute(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        return false
    }

    static func volume(up: Bool) {
        for state in [0xA, 0xB] {
            let data = ((up ? 0 : 1) << 16) | (state << 8)
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)), timestamp: 0,
                windowNumber: 0, context: nil, subtype: 8, data1: data, data2: -1)
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
    }
}

// Terminal may interpret modified arrow events as text, including inside a CLI.
// Use the host application's own tab menu and never fall back to typing there.
enum NavigationAction: Equatable, Sendable {
    case terminalTab(next: Bool, appleTerminal: Bool)
    case codexTask(next: Bool)
    case terminalLine(up: Bool)
    case editorShortcut

    init(profile: Profile, bundle: String, next: Bool) {
        if Profile.terminal.accepts(bundle) {
            self = .terminalTab(next: next, appleTerminal: bundle == "com.apple.Terminal")
        } else if profile == .codex {
            self = .codexTask(next: next)
        } else {
            self = .editorShortcut
        }
    }

    func matches(title: String, item: AXUIElement? = nil) -> Bool {
        switch self {
        case .terminalTab(let next, let appleTerminal):
            let names = next
                ? ["Show Next Tab", "Next Tab", "Select Next Tab", "显示下一个标签页", "下一个标签页", "顯示下一個標籤頁"]
                : ["Show Previous Tab", "Previous Tab", "Select Previous Tab", "显示上一个标签页", "上一个标签页", "顯示上一個標籤頁"]
            if names.contains(title) { return true }
            // Localized Terminal menus identify Control-Tab by virtual key and modifiers.
            guard appleTerminal, let item,
                  attribute(item, kAXMenuItemCmdVirtualKeyAttribute) as? Int == 48,
                  let flags = attribute(item, kAXMenuItemCmdModifiersAttribute) as? Int else { return false }
            let controlOnly = (1 << 2) | (1 << 3)
            return flags == (next ? controlOnly : controlOnly | 1)
        case .terminalLine(let up):
            let names = up ? ["Line Up", "上一行", "向上捲動一行", "1行上へ"]
                           : ["Line Down", "下一行", "向下捲動一行", "1行下へ"]
            if names.contains(title) { return true }
            // Terminal's localized line commands use Option-Command-Page Up/Down.
            guard let item,
                  attribute(item, kAXMenuItemCmdVirtualKeyAttribute) as? Int == (up ? 116 : 121),
                  attribute(item, kAXMenuItemCmdModifiersAttribute) as? Int == 2 else { return false }
            return true
        case .codexTask(let next):
            let names = next ? ["Next Task", "下一个任务", "下一个会话"] : ["Previous Task", "上一个任务", "上一个会话"]
            return names.contains(title)
        case .editorShortcut: return false
        }
    }
}
