import Foundation

/// Tells when a page that is still coming in can be read. Adverts and trackers can go on loading long after the text is
/// there, and some pages say they are done before their text has come, so what the page shows counts as well.
struct PageArrival {
    private static let settledSeconds = 0.15
    private static let settledWhileLoadingSeconds = 0.8
    /// After this a page that has loaded counts as it is: with no text, or with text that never stops changing.
    private static let loadedSeconds = 2.0

    private var text: PageText?
    private var sameSince: TimeInterval = 0
    private var loadedSince: TimeInterval?

    /// - Parameter progress: From 0 to 1. Nil if the browser does not say.
    mutating func isReady(progress: Double?, text now: PageText, at time: TimeInterval) -> Bool {
        if now != text {
            text = now
            sameSince = time
        }
        let hasLoaded = (progress ?? 0) >= 1
        loadedSince = hasLoaded ? loadedSince ?? time : nil
        if let loadedSince, time - loadedSince >= Self.loadedSeconds { return true }
        guard !now.blocks.isEmpty else { return false }
        return time - sameSince >= (hasLoaded ? Self.settledSeconds : Self.settledWhileLoadingSeconds)
    }
}
