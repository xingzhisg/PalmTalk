import Foundation
import IOKit.hid

// RC003 keyboard report 1 contains three little-endian, 16-bit usages.
// Some macOS drivers deliver the report ID as the first byte as well.
struct RemoteInput {
    private var held = Set<RemoteKey>()
    private var usesReports = false
    private var arrayKeys = Set<RemoteKey>()

    mutating func report(_ bytes: [UInt8]) -> [ButtonEvent] {
        guard bytes.count == 6 || (bytes.count == 7 && bytes.first == 1) else { return [] }
        let data = Array(bytes.suffix(6))
        var keys = Set<RemoteKey>()
        for i in stride(from: 0, to: 6, by: 2) {
            let usage = UInt32(data[i]) | UInt32(data[i + 1]) << 8
            if usage == 0 { continue }
            guard let key = RemoteKey.usageMap[usage] else { return [] }
            keys.insert(key)
        }
        if !keys.isEmpty { usesReports = true }
        return update(keys)
    }

    mutating func element(usage: UInt32, value: Int) -> [ButtonEvent] {
        guard !usesReports else { return [] }
        if usage == UInt32.max || usage == 0 {
            let raw = UInt(bitPattern: value)
            let keys = Set([0, 16, 32].compactMap { shift in
                RemoteKey.usageMap[UInt32((raw >> shift) & 0xffff)]
            })
            guard value == 0 || !keys.isEmpty else { return [] }
            let next = held.subtracting(arrayKeys).union(keys)
            arrayKeys = keys
            return update(next)
        }
        guard let key = RemoteKey.usageMap[usage] else { return [] }
        var next = held
        if value == 0 { next.remove(key) } else { next.insert(key) }
        return update(next)
    }

    private mutating func update(_ next: Set<RemoteKey>) -> [ButtonEvent] {
        let now = DispatchTime.now().uptimeNanoseconds
        let releases = held.subtracting(next).map { ButtonEvent(key: $0, isDown: false, timeNs: now) }
        let presses = next.subtracting(held).map { ButtonEvent(key: $0, isDown: true, timeNs: now) }
        held = next
        return releases + presses
    }
}

// IOKit delivers callbacks on the main run loop. Only the matching Xiaomi
// vendor/product pair is opened, without seizing the system keyboard.
final class HIDEngine: @unchecked Sendable {

    private static var vendorID: Int  { RemoteIdentity.vendorID }
    private static var productID: Int { RemoteIdentity.productID }
    private static let keyboardUsagePage: UInt32 = 0x07
    private var input = RemoteInput()

    private weak var delegate: HIDEngineDelegate?
    private var manager: IOHIDManager?

    private var devices: Set<ObjectIdentifier> = []
    var hasDevice: Bool { !devices.isEmpty }
    var onDevicesChanged: (() -> Void)?


    init(delegate: HIDEngineDelegate?) {
        self.delegate = delegate
    }

    // MARK: - 生命周期

    func start() -> Bool {
        guard manager == nil else { return true }

        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = mgr

        let match: [String: Any] = [
            kIOHIDVendorIDKey as String:  Self.vendorID,
            kIOHIDProductIDKey as String: Self.productID,
        ]
        IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)

        // self 以 unretained opaque 指针传进 C 回调；HIDEngine 生命周期覆盖 manager。
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputReportCallback(mgr, HIDEngine.reportCallback, ctx)
        IOHIDManagerRegisterInputValueCallback(mgr, HIDEngine.inputValueCallback, ctx)
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, HIDEngine.deviceMatchedCallback, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, HIDEngine.deviceRemovedCallback, ctx)

        // .commonModes：GUI 模式下主 runloop 常处于事件追踪等非 default 模式
        // （拖动窗口/菜单打开时），default 模式会饿死 IOHID 回调——用 common modes 保回调不断流。
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)

        // 只走监听模式，绝不 seize——失败后 Close 重开会让 manager 收不到任何事件。
        let ret = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        guard ret == kIOReturnSuccess else {
            delegate?.hidLog(String(format: "HID: open failed 0x%08X", ret))
            stop()
            return false
        }
        delegate?.hidLog("HID: listening")
        return true
    }

    deinit { stop() }

    func stop() {
        guard let mgr = manager else { return }
        IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = nil
        devices.removeAll()
        input = RemoteInput()
    }

    // MARK: - 事件处理（回调线程）

    private func handleInputValue(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let usagePage = IOHIDElementGetUsagePage(element)
        guard usagePage == Self.keyboardUsagePage else { return }

        let events = input.element(usage: IOHIDElementGetUsage(element), value: IOHIDValueGetIntegerValue(value))
        for event in events { delegate?.hidButton(event) }
    }

    private static let reportCallback: IOHIDReportCallback = { context, result, _, type, id, bytes, length in
        guard let context, result == kIOReturnSuccess, type == kIOHIDReportTypeInput,
              id == 1, length == 6 || length == 7 else { return }
        let engine = Unmanaged<HIDEngine>.fromOpaque(context).takeUnretainedValue()
        let events = engine.input.report(Array(UnsafeBufferPointer(start: bytes, count: length)))
        for event in events { engine.delegate?.hidButton(event) }
    }

    private func handleDeviceMatched(_ device: IOHIDDevice) {
        delegate?.hidLog("HID: connected")
        if devices.insert(ObjectIdentifier(device)).inserted { onDevicesChanged?() }
    }

    private func handleDeviceRemoved(_ device: IOHIDDevice) {
        input = RemoteInput()
        delegate?.hidLog("HID: disconnected")
        if devices.remove(ObjectIdentifier(device)) != nil { onDevicesChanged?() }
    }

    // MARK: - C 回调蹦床（无捕获，可转 @convention(c) 指针）

    private static let inputValueCallback: IOHIDValueCallback = { context, result, _, value in
        guard result == kIOReturnSuccess, let context else { return }
        let engine = Unmanaged<HIDEngine>.fromOpaque(context).takeUnretainedValue()
        engine.handleInputValue(value)
    }

    private static let deviceMatchedCallback: IOHIDDeviceCallback = { context, result, _, device in
        guard result == kIOReturnSuccess, let context else { return }
        let engine = Unmanaged<HIDEngine>.fromOpaque(context).takeUnretainedValue()
        engine.handleDeviceMatched(device)
    }

    private static let deviceRemovedCallback: IOHIDDeviceCallback = { context, _, _, device in
        guard let context else { return }
        let engine = Unmanaged<HIDEngine>.fromOpaque(context).takeUnretainedValue()
        engine.handleDeviceRemoved(device)
    }
}
