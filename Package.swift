// swift-tools-version: 6.2
import Foundation
import PackageDescription

// With Command Line Tools only, swift-testing's Testing.framework lives outside
// the default search path. Add it only when xcode-select points at CLT.
let cltFrameworks = "/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
func selectedDeveloperDir() -> String? {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
    task.arguments = ["-p"]
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    do {
        try task.run()
    } catch {
        return nil
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    guard task.terminationStatus == 0, let path = String(data: data, encoding: .utf8) else { return nil }
    return URL(fileURLWithPath: path.trimmingCharacters(in: .whitespacesAndNewlines)).resolvingSymlinksInPath().path
}
let cltDeveloperDir = URL(fileURLWithPath: "/Library/Developer/CommandLineTools").resolvingSymlinksInPath().path
let hasCLTTesting = selectedDeveloperDir() == cltDeveloperDir
    && FileManager.default.fileExists(atPath: cltFrameworks + "/Testing.framework")

let testSwiftSettings: [SwiftSetting] = hasCLTTesting
    ? [.unsafeFlags(["-F", cltFrameworks, "-Xfrontend", "-disable-cross-import-overlays"])]
    : []
let testLinkerSettings: [LinkerSetting] = hasCLTTesting
    ? [.unsafeFlags(["-F", cltFrameworks, "-Xlinker", "-rpath", "-Xlinker", cltFrameworks])]
    : []

let package = Package(
    name: "ctrl",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "CtrlCore", targets: ["CtrlCore"]),
        .library(name: "CtrlSystem", targets: ["CtrlSystem"]),
        .library(name: "CtrlInference", targets: ["CtrlInference"]),
        .executable(name: "ctrl", targets: ["ctrl"]),
    ],
    targets: [
        .target(
            name: "CtrlCore",
            dependencies: []
        ),
        .target(
            name: "CtrlSystem",
            dependencies: ["CtrlCore"],
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreImage"),
                .linkedFramework("ImageIO"),
            ]
        ),
        .target(
            name: "CtrlInference",
            dependencies: ["CtrlCore"],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
            ]
        ),
        .executableTarget(
            name: "ctrl",
            dependencies: ["CtrlCore", "CtrlSystem", "CtrlInference"]
        ),
        .testTarget(
            name: "CtrlCoreTests",
            dependencies: ["CtrlCore"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "CtrlInferenceTests",
            dependencies: ["CtrlCore", "CtrlInference"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "CtrlSystemTests",
            dependencies: ["CtrlCore", "CtrlSystem"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
    ]
)
