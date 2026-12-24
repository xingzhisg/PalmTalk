// swift-tools-version: 6.0
import PackageDescription
import Foundation

let prefix = ProcessInfo.processInfo.environment["PALMTALK_WHISPER_PREFIX"]
let includeFlags: [SwiftSetting] = prefix.map { root in
    let ggml = URL(fileURLWithPath: root).deletingLastPathComponent().appendingPathComponent("ggml/include")
    return [.unsafeFlags(["-I", "Native", "-Xcc", "-I" + root + "/include", "-Xcc", "-I" + ggml.path])]
} ?? []

let package = Package(
    name: "PalmTalk",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "PalmTalk", path: "Sources",
            swiftSettings: includeFlags,
            linkerSettings: prefix.map { [.unsafeFlags(["-L" + $0 + "/lib", "-Xlinker", "-rpath", "-Xlinker", $0 + "/lib"])] } ?? []
        ),
        .testTarget(name: "PalmTalkTests", dependencies: ["PalmTalk"], path: "Tests")
    ]
)
