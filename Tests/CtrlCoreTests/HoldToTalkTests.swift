import Testing

@testable import CtrlCore

/// A keyboard as macOS shows it to an app without permissions: what is down is known at once, but presses only every
/// half second. Reads it every 10 ms, as ctrl does.
private struct Press {
    /// When Control goes down and up, in seconds.
    var control: ClosedRange<Double>
    var keys: [Double] = []
    /// When another modifier or a mouse button is down.
    var other: ClosedRange<Double>?
    var wordsAt: Double?
    /// When within each half second macOS refreshes its count.
    var beat = 0.0

    func run(_ hold: inout HoldToTalk, until end: Double) -> [HoldToTalk.Effect] {
        var effects: [HoldToTalk.Effect] = []
        for step in 0...Int(end * 100) {
            let now = Double(step) / 100
            if let wordsAt, wordsAt <= now, now < wordsAt + 0.01 { hold.wordsHeard() }
            let refreshed = ((now - beat) / 0.5 + 1e-9).rounded(.down) * 0.5 + beat
            effects += hold.read(HoldToTalk.Reading(
                isDown: control.contains(now), otherIsDown: other?.contains(now) ?? false,
                presses: 100 + UInt32(keys.count { $0 <= refreshed })
            ), at: now)
        }
        return effects
    }

    func run(until end: Double = 6) -> [HoldToTalk.Effect] {
        var hold = HoldToTalk()
        return run(&hold, until: end)
    }
}

private let beats = stride(from: 0.0, to: 0.5, by: 0.05)

@Suite("Holding a key to talk")
struct HoldToTalkTests {
    @Test("Holding Control and talking is heard, however long")
    func talking() {
        for beat in beats {
            #expect(Press(control: 1...3, wordsAt: 2.2, beat: beat).run() == [.start, .announce, .finish(isSure: true)])
            let long = Press(control: 1...120, wordsAt: 2.2, beat: beat).run(until: 121)
            #expect(long == [.start, .announce, .finish(isSure: true)])
        }
    }

    @Test("Typing just before Control does not throw away what is said")
    func typingBefore() {
        for beat in beats {
            let press = Press(control: 1...3, keys: [0.7, 0.8, 0.9, 0.99], wordsAt: 2.2, beat: beat)
            #expect(press.run() == [.start, .announce, .finish(isSure: true)])
        }
    }

    @Test("⌃C, ⌃-click and a tap of Control show and sound nothing", arguments: [0.1, 0.17, 0.3, 0.515, 0.635])
    func quickShortcut(seconds: Double) {
        for beat in beats {
            let effects = Press(control: 1...(1 + seconds), keys: [1 + seconds / 2], beat: beat).run()
            #expect(effects == (seconds < 0.18 ? [] : [.start, .cancel]))
        }
    }

    @Test("⌃C ⌃VVVVV with Control held throughout is never sent, and stays off until Control is let go")
    func copyAndPasteRepeatedly() {
        for beat in beats {
            let keys = [1.3] + stride(from: 1.6, to: 4, by: 0.15)
            let effects = Press(control: 1...4, keys: keys, beat: beat).run()
            #expect(effects == [.start, .cancel] || effects == [.start, .announce, .reject])
        }
    }

    @Test("A key after the chime and before any words stops the listening at once")
    func keyBeforeWords() {
        for beat in beats {
            #expect(Press(control: 1...4, keys: [2], beat: beat).run() == [.start, .announce, .reject])
        }
        #expect(Press(control: 1...4, other: 2...2.1).run() == [.start, .announce, .reject])
    }

    @Test("Once words were heard, typing and clicking are fine")
    func keyAfterWords() {
        for beat in beats {
            let press = Press(control: 1...5, keys: [3, 3.2, 4], other: 3...3.5, wordsAt: 2, beat: beat)
            #expect(press.run() == [.start, .announce, .finish(isSure: true)])
        }
    }

    @Test("A press let go before any words waits for a late count of keys, and no longer than that")
    func lateCount() {
        for beat in beats {
            let short = Press(control: 1...2.2, beat: beat).run()
            #expect(short == [.start, .announce, .finish(isSure: false), .confirm])
        }
        // Pressed at 2.15 and counted at 2.4, after Control was let go.
        let shortcut = Press(control: 1...2.2, keys: [2.15], beat: 0.4).run()
        #expect(shortcut == [.start, .announce, .finish(isSure: false), .rejectFinished])

        var hold = HoldToTalk()
        _ = Press(control: 1...2.2).run(&hold, until: 2.6)
        #expect(hold.isActive)
        _ = hold.read(.init(isDown: false, presses: 100), at: 2.2 + HoldToTalk.lagSeconds + 0.02)
        #expect(!hold.isActive)
    }

    @Test("Another modifier makes it a shortcut", arguments: [0.9, 1.1, 1.3, 1.6])
    func otherModifier(from start: Double) {
        let effects = Press(control: 1...3, other: start...3.5).run()
        #expect(effects == (start < 1.18 ? [] : [.start, .cancel]))
    }

    @Test("Control can be used again right after a shortcut")
    func afterShortcut() {
        var hold = HoldToTalk()
        #expect(Press(control: 1...1.3).run(&hold, until: 1.5) == [.start, .cancel])
        #expect(Press(control: 0.1...2, wordsAt: 1.2).run(&hold, until: 3) == [.start, .announce, .finish(isSure: true)])
    }

    @Test("When the keyboard can no longer be read, a press ends and one already let go is sent")
    func abandoned() {
        var hold = HoldToTalk()
        #expect(hold.abandon() == [])
        _ = Press(control: 1...9).run(&hold, until: 1.1)
        #expect(hold.abandon() == [])
        _ = Press(control: 1...9).run(&hold, until: 1.4)
        #expect(hold.abandon() == [.cancel])
        _ = Press(control: 1...2).run(&hold, until: 2.1)
        #expect(hold.abandon() == [.confirm])
        #expect(!hold.isActive)
    }
}

@Suite("Esc")
struct EscapeWatchTests {
    private func presses(downAt times: [Double], until end: Double = 5) -> [EscapeWatch.Press] {
        var watch = EscapeWatch()
        return (0...Int(end * 100)).compactMap { step in
            let now = Double(step) / 100
            return watch.read(isDown: times.contains { ($0...($0 + 0.06)).contains(now) }, at: now)
        }
    }

    @Test("Esc twice within a second is a pair, and a third starts over")
    func pairs() {
        #expect(presses(downAt: [1]) == [.once])
        #expect(presses(downAt: [1, 1.3]) == [.once, .twice])
        #expect(presses(downAt: [1, 2.5]) == [.once, .once])
        #expect(presses(downAt: [1, 1.3, 1.6]) == [.once, .twice, .once])
    }

    @Test("An Esc already down when ctrl starts looking was not meant for it")
    func alreadyDown() {
        #expect(presses(downAt: [0]) == [])
    }
}
