import AudioToolbox
import AVFoundation
import CoreGraphics
import CtrlCore
import Foundation
import Testing

@testable import CtrlSystem

private final class Recorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [Value] = []

    var values: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return _values
    }

    func add(_ value: Value) {
        lock.lock()
        _values.append(value)
        lock.unlock()
    }
}

@MainActor
private func eventually(_ what: String, _ condition: () -> Bool) async {
    for _ in 0..<400 {
        if condition() { return }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    Issue.record("Timed out waiting: \(what)")
}

// MARK: - Fake audio engine

private struct EngineFailure: Error, Equatable {}

private final class FakeEngine: MicEngine, @unchecked Sendable {
    let sink: MicAudioSink
    let changeRoute: @Sendable () -> Void
    private let lab: EngineLab
    private let lock = NSLock()
    private var _running = true

    init(_ lab: EngineLab, _ sink: MicAudioSink, _ changeRoute: @escaping @Sendable () -> Void) {
        self.lab = lab
        self.sink = sink
        self.changeRoute = changeRoute
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _running
    }

    func halt() {
        lock.lock()
        _running = false
        lock.unlock()
    }

    let voiceProcessingActive = true
    let playbackRMS = 0.0
    func playSpeech(_ wav: Data, rate: Float, onFinished: @escaping @Sendable () -> Void) -> Bool { true }
    func playCue(_ wav: Data, onFinished: @escaping @Sendable () -> Void) -> Bool { true }
    func stopPlayback() {}

    func tearDown() {
        halt()
        lab.log.add("down on main: \(Thread.isMainThread)")
    }
}

/// Builds `FakeEngine`s for a `MicStreamer`, optionally as slowly as the test says or not at all.
private final class EngineLab: @unchecked Sendable {
    let log = Recorder<String>()
    let engines = Recorder<FakeEngine>()
    let options = Recorder<MicEngineOptions>()
    /// Builds wait here, one signal each, when `slow` is set.
    let finishBuild = DispatchSemaphore(value: 0)
    let slow: Bool
    private let fails: @Sendable (_ build: Int, MicEngineOptions) -> Bool
    private let bornStopped: Bool

    init(
        slow: Bool = false,
        bornStopped: Bool = false,
        fails: @escaping @Sendable (_ build: Int, MicEngineOptions) -> Bool = { _, _ in false }
    ) {
        self.slow = slow
        self.bornStopped = bornStopped
        self.fails = fails
    }

    @MainActor
    func makeMic() -> MicStreamer {
        MicStreamer { [self] options, sink, changeRoute in
            self.options.add(options)
            let build = self.options.values.count
            log.add("build on main: \(Thread.isMainThread)")
            if slow { finishBuild.wait() }
            if fails(build, options) { throw EngineFailure() }
            let engine = FakeEngine(self, sink, changeRoute)
            if bornStopped, build == 1 { engine.halt() }
            engines.add(engine)
            return engine
        }
    }
}

/// 24 kHz mono audio whose samples all equal `value`, so chunks can be told apart.
private func audio(_ value: Int16, frames: Int) -> AVAudioPCMBuffer {
    let buffer = AVAudioPCMBuffer(pcmFormat: PCMConverter.outputFormat, frameCapacity: AVAudioFrameCount(frames))!
    buffer.frameLength = AVAudioFrameCount(frames)
    for i in 0..<frames { buffer.int16ChannelData![0][i] = value }
    return buffer
}

private func samples(_ data: Data) -> [Int16] {
    data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
}

@Suite("Microphone start and stop")
@MainActor
struct MicStreamerTests {
    private let chunk = PCMChunker().samplesPerChunk

    @Test("A slow microphone start leaves the main thread free and reports ready only when it is")
    func slowStartKeepsMainFree() async throws {
        let lab = EngineLab(slow: true)
        let mic = lab.makeMic()
        let start = Task { try await mic.start() }
        await eventually("the build to begin") { lab.options.values.count == 1 }

        // These lines run on the main actor while the engine is still being built.
        #expect(!mic.running)
        let cuePlayed = mic.playCue(Data()) {}
        #expect(!cuePlayed)

        lab.finishBuild.signal()
        try await start.value
        #expect(mic.running)
        #expect(mic.engineRunning)
        #expect(lab.log.values == ["build on main: false"])
    }

    @Test("Releasing during a slow start cancels it and leaves no microphone open")
    func releaseDuringStart() async throws {
        let lab = EngineLab(slow: true)
        let mic = lab.makeMic()
        var heard = 0
        mic.onChunk = { _ in heard += 1 }
        let start = Task { try await mic.start() }
        await eventually("the build to begin") { lab.options.values.count == 1 }

        #expect(mic.stop() == nil)
        lab.finishBuild.signal()
        await #expect(throws: CancellationError.self) { try await start.value }
        #expect(!mic.running)
        await eventually("the engine to be torn down") { lab.log.values.contains("down on main: false") }
        lab.engines.values[0].sink.receive(audio(1, frames: chunk))
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(heard == 0)
    }

    @Test("Pressing again after a cancelled start works, and starts that never got their turn are skipped")
    func pressAgainAfterCancelledStart() async throws {
        let lab = EngineLab(slow: true)
        let mic = lab.makeMic()
        let first = Task { try await mic.start() }
        await eventually("the first build to begin") { lab.options.values.count == 1 }
        mic.stop()
        let second = Task { try await mic.start() }
        await Task.yield()
        mic.stop()
        let third = Task { try await mic.start() }
        await Task.yield()

        lab.finishBuild.signal()
        lab.finishBuild.signal()
        await #expect(throws: CancellationError.self) { try await first.value }
        await #expect(throws: CancellationError.self) { try await second.value }
        try await third.value
        #expect(mic.running)
        #expect(lab.options.values.count == 2)
    }

    @Test("A press during another start shares its engine")
    func startsAreShared() async throws {
        let lab = EngineLab(slow: true)
        let mic = lab.makeMic()
        let live = Task { try await mic.start() }
        let press = Task { try await mic.start() }
        await eventually("the build to begin") { lab.options.values.count == 1 }
        lab.finishBuild.signal()
        try await live.value
        try await press.value
        try await mic.start()
        #expect(lab.options.values.count == 1)
    }

    @Test("Audio arrives in order, and stopping returns what was not delivered yet")
    func audioOrderAndTail() async throws {
        let lab = EngineLab()
        let mic = lab.makeMic()
        var heard: [Int16] = []
        mic.onChunk = { heard.append(samples($0)[0]) }
        try await mic.start()
        let sink = lab.engines.values[0].sink
        for value in 1...3 { sink.receive(audio(Int16(value), frames: chunk)) }
        await eventually("three chunks") { heard.count == 3 }
        #expect(heard == [1, 2, 3])

        // No suspension between these, so the main actor has not taken them when the capture stops.
        sink.receive(audio(4, frames: chunk))
        sink.receive(audio(5, frames: chunk / 2))
        let tail = try #require(mic.stop())
        #expect(samples(tail) == Array(repeating: 4, count: chunk) + Array(repeating: 5, count: chunk / 2))
        #expect(!mic.running)

        sink.receive(audio(6, frames: chunk))
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(heard == [1, 2, 3])
        #expect(mic.stop() == nil)
    }

    @Test("Audio captured before the start is reported is still delivered")
    func audioBeforeReady() async throws {
        let captured = chunk
        let mic = MicStreamer { _, sink, changeRoute in
            sink.receive(audio(7, frames: captured))
            return FakeEngine(EngineLab(), sink, changeRoute)
        }
        var heard: [Int16] = []
        mic.onChunk = { heard.append(samples($0)[0]) }
        try await mic.start()
        #expect(heard == [7])
    }

    @Test("Silence from a headset that is still connecting is delivered, but only real sound makes it ready")
    func silenceIsNotSound() async throws {
        let lab = EngineLab()
        let mic = lab.makeMic()
        var events: [String] = []
        mic.onReady = { events.append("sound") }
        mic.onChunk = { events.append(samples($0).contains { $0 != 0 } ? "loud chunk" : "silent chunk") }
        #expect(!mic.isReady)
        try await mic.start()
        let sink = lab.engines.values[0].sink
        sink.receive(audio(0, frames: chunk))
        await eventually("the silent chunk") { events.count == 1 }
        #expect(!mic.isReady)

        sink.receive(audio(1, frames: chunk / 2)) // reported before there is a whole chunk to deliver
        await eventually("the first sound") { events.count == 2 }
        #expect(mic.isReady)
        sink.receive(audio(1, frames: chunk / 2))
        await eventually("the loud chunk") { events.count == 3 }
        #expect(events == ["silent chunk", "sound", "loud chunk"])

        mic.stop()
        #expect(!mic.isReady)
    }

    @Test("Only the processed microphone channel counts as sound, not what the speakers are playing")
    func soundChannel() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64))
        buffer.frameLength = 64
        let channels = try #require(buffer.floatChannelData)
        for i in 0..<64 {
            channels[0][i] = -0.0
            channels[1][i] = 0.5
        }
        #expect(!MicReadyWatch.hasSound(buffer.audioBufferList))
        channels[0][63] = 1e-6
        #expect(MicReadyWatch.hasSound(buffer.audioBufferList))
    }

    @Test("The built-in microphone is ready at its first audio, and any other at its first sound, reported once")
    func readyWatch() async throws {
        var generic = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_GenericOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0
        )
        let component = try #require(AudioComponentFindNext(nil, &generic))
        var created: AudioUnit?
        #expect(AudioComponentInstanceNew(component, &created) == noErr)
        let unit = try #require(created)
        defer { AudioComponentInstanceDispose(unit) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8))
        buffer.frameLength = 8
        let channel = try #require(buffer.floatChannelData)[0]

        for needsSound in [false, true] {
            let reports = Recorder<String>()
            let watch = try #require(MicReadyWatch(unit: unit, needsSound: needsSound) { reports.add("ready") })
            for i in 0..<8 { channel[i] = 0 }
            watch.rendered(buffer.audioBufferList)
            try await Task.sleep(nanoseconds: 20_000_000)
            #expect(reports.values.count == (needsSound ? 0 : 1))
            channel[3] = 0.1
            watch.rendered(buffer.audioBufferList)
            await eventually("ready") { reports.values.count == 1 }
            watch.rendered(buffer.audioBufferList)
            try await Task.sleep(nanoseconds: 20_000_000)
            #expect(reports.values.count == 1)
            watch.detach(from: unit)
        }
    }

    @Test("Only a device Core Audio calls built in counts as built in")
    func builtInDevices() {
        #expect(!AudioDeviceCatalog.isBuiltIn(0))
        for device in AudioDeviceCatalog.inputDevices() where device.uid == "BuiltInMicrophoneDevice" {
            #expect(AudioDeviceCatalog.isBuiltIn(device.id))
        }
    }

    @Test("Ready is reported once, before the first audio, however early the engine knows")
    func readyComesFirst() async throws {
        for early in [false, true] {
            let mic = MicStreamer { _, sink, changeRoute in
                if early { sink.becameReady() } // before the start itself is reported
                return FakeEngine(EngineLab(), sink, changeRoute)
            }
            var events: [String] = []
            mic.onReady = { events.append("ready") }
            mic.onChunk = { _ in events.append("audio") }
            try await mic.start()
            #expect(events == (early ? ["ready"] : []))

            let lab = EngineLab()
            let other = lab.makeMic()
            var otherEvents: [String] = []
            other.onReady = { otherEvents.append("ready") }
            other.onChunk = { _ in otherEvents.append("audio") }
            try await other.start()
            let sink = lab.engines.values[0].sink
            if early { sink.becameReady() }
            sink.receive(audio(1, frames: chunk))
            await eventually("audio") { otherEvents.contains("audio") }
            sink.becameReady()
            sink.receive(audio(2, frames: chunk))
            await eventually("more audio") { otherEvents.count == 3 }
            #expect(otherEvents == ["ready", "audio", "audio"])

            other.stop()
            sink.becameReady()
            try await Task.sleep(nanoseconds: 20_000_000)
            #expect(otherEvents.count == 3)
        }
    }

    @Test("Without echo cancellation the microphone still starts, and a total failure is reported and retryable")
    func fallbackAndFailure() async throws {
        let noAEC = EngineLab(fails: { _, options in options.voiceProcessing })
        let mic = noAEC.makeMic()
        mic.deviceID = 42
        try await mic.start()
        #expect(mic.running)
        #expect(noAEC.options.values.map(\.voiceProcessing) == [true, false])
        #expect(noAEC.options.values.map(\.deviceID) == [42, 42])

        let broken = EngineLab(fails: { build, _ in build <= 2 })
        let other = broken.makeMic()
        await #expect(throws: EngineFailure.self) { try await other.start() }
        #expect(!other.running)
        try await other.start()
        #expect(other.running)
    }

    @Test("A device change rebuilds the engine, even one that lands before the start is reported")
    func deviceChangeRecovers() async throws {
        for bornStopped in [false, true] {
            let lab = EngineLab(bornStopped: bornStopped)
            let mic = lab.makeMic()
            var recovered = 0
            mic.onConfigurationRecovered = { recovered += 1 }
            mic.onConfigurationError = { Issue.record("unexpected \($0)") }
            try await mic.start()
            if !bornStopped { lab.engines.values[0].changeRoute() }
            await eventually("recovery") { recovered == 1 }
            #expect(mic.running)
            #expect(mic.engineRunning)
            #expect(lab.engines.values.count == 2)

            lab.engines.values[0].changeRoute() // a late notice about the replaced engine
            try await Task.sleep(nanoseconds: 250_000_000)
            #expect(lab.engines.values.count == 2)
        }
    }

    @Test("A device change that cannot be recovered is reported")
    func deviceChangeFails() async throws {
        let lab = EngineLab(fails: { build, _ in build > 1 })
        let mic = lab.makeMic()
        var failures = 0
        mic.onConfigurationRecovered = { Issue.record("must not claim recovery") }
        mic.onConfigurationError = { _ in failures += 1 }
        try await mic.start()
        lab.engines.values[0].changeRoute()
        await eventually("the failure") { failures == 1 }
        #expect(!mic.running)
    }

    @Test("Releasing while a device change is being recovered stays stopped, without an error")
    func releaseDuringRecovery() async throws {
        let lab = EngineLab(slow: true)
        let mic = lab.makeMic()
        mic.onConfigurationRecovered = { Issue.record("must not claim recovery") }
        mic.onConfigurationError = { Issue.record("unexpected \($0)") }
        lab.finishBuild.signal()
        try await mic.start()
        lab.engines.values[0].changeRoute()
        await eventually("the rebuild to begin") { lab.options.values.count == 2 }
        mic.stop()
        lab.finishBuild.signal()
        await eventually("both engines to be torn down") { lab.log.values.filter { $0.hasPrefix("down") }.count == 2 }
        #expect(!mic.running)
    }

    @Test("Quitting waits for the engine to shut down")
    func quitWaits() async throws {
        let lab = EngineLab()
        let mic = lab.makeMic()
        try await mic.start()
        mic.stopBeforeQuit()
        #expect(lab.log.values.last == "down on main: false")
    }
}

// MARK: - Missed releases

/// A keyboard whose physical state the test sets, separately from the events the hook reports.
private final class FakeKeyboard: @unchecked Sendable {
    private let lock = NSLock()
    private var _controlDown = false

    var controlDown: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _controlDown
        }
        set {
            lock.lock()
            _controlDown = newValue
            lock.unlock()
        }
    }

    var reader: KeyStateReader {
        KeyStateReader(flags: { [self] in controlDown ? CGEventFlags.maskControl.rawValue : 0 }, isKeyDown: { _ in false })
    }
}

@Suite("Push-to-Talk releases the keyboard hook never reports")
@MainActor
struct MissedReleaseTests {
    private let keyboard = FakeKeyboard()
    private let effects = Recorder<String>()
    private let monitor: GlobalInputMonitor

    init() {
        monitor = GlobalInputMonitor(holdThresholdMs: 0, keyState: keyboard.reader)
        monitor.onPTTStartListening = { [effects] in effects.add("start") }
        monitor.onPTTFinishListening = { [effects] in effects.add("finish") }
        monitor.onPTTCancelPreCapture = { [effects] in effects.add("cancel") }
    }

    private func report(control down: Bool, tag: Int64 = 0) throws {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 59, keyDown: down))
        event.type = .flagsChanged
        event.flags = down ? .maskControl : []
        event.setIntegerValueField(.eventSourceUserData, value: tag)
        _ = monitor.handleCGEvent(.flagsChanged, event)
    }

    private func press() throws {
        keyboard.controlDown = true
        try report(control: true)
        #expect(effects.values == ["start"])
    }

    @Test("A reported release ends the press once")
    func reportedRelease() throws {
        try press()
        monitor.checkHeldKey()
        keyboard.controlDown = false
        try report(control: false)
        monitor.checkHeldKey()
        monitor.checkHeldKey()
        #expect(effects.values == ["start", "finish"])
    }

    @Test("An unreported release ends the press by itself, and a late report changes nothing")
    func unreportedRelease() async throws {
        try press()
        keyboard.controlDown = false
        await eventually("the regular check to end the press") { effects.values.count == 2 }
        try report(control: false)
        #expect(effects.values == ["start", "finish"])
    }

    @Test("A release while the hook was off ends the press as soon as the hook is back")
    func releaseWhileHookOff() throws {
        for reason in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            let before = effects.values.count
            keyboard.controlDown = true
            try report(control: true)
            keyboard.controlDown = false
            monitor.hookWasDisabled(reason)
            #expect(effects.values.suffix(from: before) == ["start", "finish"])
        }
    }

    @Test("A press survives the hook being switched off while the key is still down")
    func hookOffWhileHeld() throws {
        try press()
        monitor.hookWasDisabled(.tapDisabledByTimeout)
        for _ in 0..<10 { monitor.checkHeldKey() }
        #expect(effects.values == ["start"])
        try report(control: false)
        #expect(effects.values == ["start", "finish"])
    }

    @Test("ctrl typing during a press does not end it")
    func ownTypingDuringPress() throws {
        try press()
        keyboard.controlDown = false // what macOS can report after ctrl types, although the key is still held
        try report(control: false, tag: Ctrl.eventTag)
        for _ in 0..<10 { monitor.checkHeldKey() }
        #expect(effects.values == ["start"])
        try report(control: false)
        #expect(effects.values == ["start", "finish"])
    }

    @Test("Changing another setting during a press keeps its release")
    func settingsDuringPress() throws {
        try press()
        monitor.updateSettings(
            trigger: .controlKey, holdThresholdMs: 200, commandBarShortcut: "option+space", pointerTolerance: .standard
        )
        try report(control: false)
        #expect(effects.values == ["start", "finish"])
    }

    @Test("Changing the Push-to-Talk key during a press cancels it")
    func triggerChangeDuringPress() throws {
        try press()
        monitor.updateSettings(
            trigger: .rightOption, holdThresholdMs: 0, commandBarShortcut: "option+space", pointerTolerance: .standard
        )
        #expect(effects.values == ["start", "cancel"])
        try report(control: false)
        #expect(effects.values == ["start", "cancel"])
    }
}
