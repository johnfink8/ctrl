// swift-tools-version: 6.2
import Foundation
import PackageDescription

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
        .library(name: "CtrlAudio", targets: ["CtrlAudio"]),
        .library(name: "CtrlAgent", targets: ["CtrlAgent"]),
        .library(name: "CtrlLink", targets: ["CtrlLink"]),
        .library(name: "CtrlHost", targets: ["CtrlHost"]),
        .library(name: "CtrlHotkeys", targets: ["CtrlHotkeys"]),
        .library(name: "CtrlTTS", targets: ["CtrlTTS"]),
        .executable(name: "ctrl", targets: ["ctrl"]),
        .executable(name: "CtrlApp", targets: ["CtrlApp"]),
        .executable(name: "CtrlCoreApp", targets: ["CtrlCoreApp"]),
        .executable(name: "CtrlFixtureApp", targets: ["CtrlFixtureApp"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            exact: "0.18.8",
            traits: ["TTS", "NemoTextProcessing"]
        ),
    ],
    targets: [
        .target(
            name: "CtrlCore",
            dependencies: [],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("Security"),
            ]
        ),
        .target(
            name: "CtrlSystem",
            dependencies: ["CtrlCore"],
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreImage"),
                .linkedFramework("ImageIO"),
            ]
        ),
        .target(
            name: "CtrlInference",
            dependencies: ["CtrlCore"]
        ),
        .target(
            name: "CtrlAudio",
            dependencies: ["CtrlCore", "CtrlLink", "CtrlInference"],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
            ]
        ),
        .target(
            name: "CtrlAgent",
            dependencies: ["CtrlCore", "CtrlSystem", "CtrlInference"]
        ),
        .target(
            name: "CtrlLink",
            dependencies: ["CtrlCore"]
        ),
        .target(
            name: "CtrlHost",
            dependencies: ["CtrlCore", "CtrlLink", "CtrlSystem", "CtrlInference", "CtrlAgent"]
        ),
        .target(
            name: "CtrlHotkeys",
            dependencies: ["CtrlCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
            ]
        ),
        .target(
            name: "MisakiG2P",
            exclude: ["LICENSE", "README.md"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "CtrlTTS",
            dependencies: ["CtrlCore", "MisakiG2P", .product(name: "FluidAudio", package: "FluidAudio")]
        ),
        .executableTarget(
            name: "ctrl",
            dependencies: ["CtrlCore", "CtrlLink", "CtrlSystem", "CtrlInference", "CtrlAudio", "CtrlAgent"]
        ),
        .executableTarget(
            name: "CtrlApp",
            dependencies: ["CtrlCore", "CtrlLink", "CtrlHotkeys", "CtrlAudio"],
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("SystemConfiguration")]
        ),
        .executableTarget(
            name: "CtrlCoreApp",
            dependencies: ["CtrlCore", "CtrlLink", "CtrlHost", "CtrlSystem", "CtrlAgent", "CtrlTTS"],
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("SystemConfiguration")]
        ),
        .executableTarget(
            name: "CtrlFixtureApp",
            dependencies: []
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
        .testTarget(
            name: "CtrlAudioTests",
            dependencies: ["CtrlCore", "CtrlLink", "CtrlAudio"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "CtrlTTSTests",
            dependencies: ["CtrlCore", "CtrlTTS"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "CtrlAgentTests",
            dependencies: ["CtrlCore", "CtrlSystem", "CtrlInference", "CtrlAgent"],
            exclude: ["Fixtures"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "CtrlHotkeysTests",
            dependencies: ["CtrlCore", "CtrlHotkeys"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "CtrlLinkTests",
            dependencies: ["CtrlCore", "CtrlLink"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "CtrlAppTests",
            dependencies: ["CtrlApp", "CtrlCore", "CtrlLink"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "CtrlHostTests",
            dependencies: ["CtrlCore", "CtrlLink", "CtrlSystem", "CtrlInference", "CtrlAgent", "CtrlHost"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
    ]
)
