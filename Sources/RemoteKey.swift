// Adapted from MiRemote. See Notices/MiRemote-LICENSE.
import Foundation
import IOKit

enum RemoteIdentity {
    static let vendorID = 0x2717
    static let productID = 0x32B8

    // Inspect the connected HID service without opening it or monitoring keystrokes.
    static func connectedName() -> String? {
        guard let query = IOServiceMatching("IOHIDDevice") as NSMutableDictionary? else { return nil }
        query["IOPropertyMatch"] = ["VendorID": vendorID, "ProductID": productID]
        let device = IOServiceGetMatchingService(kIOMainPortDefault, query)
        guard device != 0 else { return nil }
        defer { IOObjectRelease(device) }
        let product = IORegistryEntryCreateCFProperty(device, "Product" as CFString, kCFAllocatorDefault, 0)
        return product?.takeRetainedValue() as? String ?? "Xiaomi Remote 2 Pro"
    }
}

enum RemoteKey: String, CaseIterable, Codable {
    case power, voice, up, down, left, right, ok, back, home, menu, tv, volUp, volDown

    static let usageMap: [UInt32: RemoteKey] = [
        0x66: .power, 0x3E: .voice,
        0x52: .up, 0x51: .down, 0x50: .left, 0x4F: .right, 0x28: .ok,
        0xF1: .back, 0x4A: .home, 0x65: .menu, 0x35: .tv,
        0x80: .volUp, 0x81: .volDown,
    ]
}

/// 原始按键事件（HIDEngine 产出）
struct ButtonEvent {
    let key: RemoteKey
    let isDown: Bool
    let timeNs: UInt64   // DispatchTime.now().uptimeNanoseconds
}

protocol HIDEngineDelegate: AnyObject {
    func hidLog(_ message: String)
    func hidButton(_ event: ButtonEvent)
}
