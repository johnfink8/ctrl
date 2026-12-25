import AppKit
import CtrlLink
import Foundation
import Testing

@testable import CtrlApp

@Suite("Watches in the menu")
@MainActor
struct WatchMenuTests {
    private final class Target: NSObject {
        @objc func cancel(_ sender: NSMenuItem) {}
        @objc func cancelAll() {}
    }

    private let target = Target()

    private func items(_ watches: [WatchInfo]) -> [NSMenuItem] {
        WatchMenu.items(for: watches, target: target, cancel: #selector(Target.cancel), cancelAll: #selector(Target.cancelAll))
    }

    @Test("Each watch shows where it stands and can be cancelled on its own")
    func list() throws {
        #expect(items([]).isEmpty)
        let now = Date()
        let review = WatchInfo(
            id: "w1", label: "Claude PR review", status: .waiting(what: "Claude to go quiet", until: now.addingTimeInterval(1)), nextStep: "Read the verdict"
        )
        let one = items([review])
        #expect(one.map(\.title) == ["Watching", "Claude PR review"])
        #expect(one[1].subtitle?.hasPrefix("Waiting for Claude to go quiet, until ") == true)
        #expect(one[1].toolTip == "Then: Read the verdict")
        let cancel = try #require(one[1].submenu?.items.first)
        #expect(cancel.representedObject as? String == "w1")
        #expect(cancel.action == #selector(Target.cancel) && cancel.target === target)

        let done = WatchInfo(id: "w2", label: String(repeating: "x", count: 200), status: .happened, nextStep: nil)
        let two = items([review, done])
        #expect(two.count == 4)
        #expect(two[2].title.count == 60)
        #expect(two[2].toolTip == nil)
        #expect(two[3].title == "Cancel All Watches")
    }

    @Test("Running work says for how long, and is stopped rather than cancelled")
    func work() {
        let now = Date()
        func work(_ id: String, _ status: WatchInfo.Status) -> WatchInfo { WatchInfo(id: id, label: "npm test", status: status, nextStep: nil) }
        #expect(work("b1", .running(since: now.addingTimeInterval(-125))).detail(now: now) == "Running for 2 min, 5 sec")
        let running = work("b1", .running(since: now)), finished = work("b2", .finished)
        let timer = WatchInfo(id: "t", label: "tea", status: .timer(due: now), nextStep: nil)

        let row = items([running])[1]
        #expect(row.title == "npm test")
        #expect(row.submenu?.items.map(\.title) == ["Stop"])
        #expect(row.submenu?.items.first?.representedObject as? String == "b1")
        #expect(items([running, finished]).last?.title == "Stop All")
        #expect(items([running, timer]).last?.title == "Cancel All")
        #expect(items([timer, timer]).last?.title == "Cancel All Watches")
    }

    @Test("A time on another day comes with its date")
    func dates() {
        let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        func detail(_ due: Date) -> String {
            WatchInfo(id: "t", label: "tea", status: .timer(due: due), nextStep: nil).detail(now: noon)
        }
        let later = noon.addingTimeInterval(3600), tomorrow = noon.addingTimeInterval(26 * 3600)
        #expect(detail(later) == "Goes off at \(later.formatted(date: .omitted, time: .shortened))")
        #expect(detail(tomorrow) == "Goes off at \(tomorrow.formatted(date: .abbreviated, time: .shortened))")
    }
}
