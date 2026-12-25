import Foundation
import Synchronization

/// Runs the fixed scripts that ask other apps about themselves.
enum AppleScript {
    struct Failure: Error, Equatable {
        let message: String
    }

    /// Runs until the script ends or the task is cancelled. macOS itself gives up on an app that has not answered for
    /// two minutes. The first time ctrl talks to an app, macOS asks the user to allow it, and that takes as long as
    /// they need.
    static func run(_ source: String, arguments: [String] = []) async -> Result<String, Failure> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source, "--"] + arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let cancelled = Mutex(false)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Result<String, Failure>, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let started = try cancelled.withLock { stop in
                            if !stop { try process.run() }
                            return !stop
                        }
                        guard started else { return done.resume(returning: .failure(Failure(message: "Cancelled."))) }
                    } catch {
                        return done.resume(returning: .failure(Failure(message: "Failed to run osascript: \(error.localizedDescription)")))
                    }
                    let output = text(out), complaint = text(err)
                    process.waitUntilExit()
                    if cancelled.withLock({ $0 }) {
                        done.resume(returning: .failure(Failure(message: "Cancelled.")))
                    } else if process.terminationStatus != 0 {
                        done.resume(returning: .failure(Failure(
                            message: complaint.isEmpty ? "osascript exited \(process.terminationStatus)" : complaint
                        )))
                    } else {
                        done.resume(returning: .success(output))
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { stop in
                stop = true
                if process.isRunning { process.terminate() }
            }
        }
    }

    private static func text(_ pipe: Pipe) -> String {
        String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
