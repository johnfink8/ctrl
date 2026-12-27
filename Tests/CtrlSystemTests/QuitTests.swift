import CtrlSystem
import Darwin
import Foundation
import Testing

@Suite("Quitting")
struct QuitTests {
    @Test("Commands do not outlive ctrl, even ones that ignore being asked to stop")
    func stopsCommands() async throws {
        // Stops every command in the process, so it gets one without the other tests in it. The commands end by themselves, or a failure would hang.
        await #expect(processExitsWith: .success) {
            let marker = "ctrl-quit-\(UUID().uuidString)"
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(marker)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }

            async let polite = CommandRunner.run(command: "echo $$ > polite; sleep 5", cwd: folder.path)
            async let stubborn = CommandRunner.run(command: "trap '' TERM; echo $$ > stubborn; for i in 1 2 3 4 5; do sleep 1; done", cwd: folder.path)
            var pids: [pid_t] = []
            for _ in 0..<400 where pids.count < 2 {
                try await Task.sleep(for: .milliseconds(10))
                pids = ["polite", "stubborn"].compactMap { name in
                    (try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8))
                        .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                }
            }
            try #require(pids.count == 2)

            CommandRunner.stopAllBeforeQuitting()
            #expect(pids.allSatisfy { kill($0, 0) != 0 })
            #expect(await polite.cancelled)
            #expect(await stubborn.cancelled)
        }
    }
}
