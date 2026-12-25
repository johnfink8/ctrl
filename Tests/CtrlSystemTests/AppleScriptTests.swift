import Foundation
import Testing

@testable import CtrlSystem

/// These scripts talk to no other app, so macOS asks for no permission.
@Suite("AppleScript")
struct AppleScriptTests {
    @Test("A long answer arrives whole")
    func longAnswer() async {
        let script = """
        on run argv
            set answer to item 1 of argv
            repeat 14 times
                set answer to answer & answer
            end repeat
            return answer
        end run
        """
        #expect(await AppleScript.run(script, arguments: ["0123456789"]) == .success(String(repeating: "0123456789", count: 16_384)))
    }

    @Test("A script that fails says why")
    func failure() async {
        let result = await AppleScript.run("error \"Not allowed to talk to Notes.\"")
        guard case .failure(let failure) = result else { return #expect(Bool(false), "It reported success") }
        #expect(failure.message.contains("Not allowed to talk to Notes."))
    }

    @Test("A script runs as long as it needs, and stops when the user says so")
    func stopping() async throws {
        async let slow = AppleScript.run("delay 5\nreturn \"done\"")
        let stopped = Task { await AppleScript.run("delay 60") }
        try await Task.sleep(for: .seconds(0.5))
        let start = Date()
        stopped.cancel()
        #expect(await stopped.value == .failure(.init(message: "Cancelled.")))
        #expect(Date().timeIntervalSince(start) < 2)
        #expect(await slow == .success("done"))
    }
}
