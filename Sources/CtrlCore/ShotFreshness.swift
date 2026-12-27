import CoreGraphics
import Foundation

/// Deterministic snapshot of screen & window state captured alongside a `look_at_screen` screenshot.
/// Compared against live OS state before any `pointer` coordinate resolves so stale clicks after
/// app switches, window moves/resizes, tab/conversation switches, or scrolling are refused hard.
public struct ShotScreenState: Equatable, Sendable {
    public var frontmostPID: Int32?
    public var frontmostAppName: String?
    public var targetPID: Int32?
    public var targetAppName: String?
    public var cropped: Bool
    public var windowNumber: Int?
    public var windowTitle: String?
    public var windowBounds: CGRect?
    public var scrollSignature: String?
    public var navEpoch: Int

    public init(
        frontmostPID: Int32? = nil,
        frontmostAppName: String? = nil,
        targetPID: Int32? = nil,
        targetAppName: String? = nil,
        cropped: Bool = true,
        windowNumber: Int? = nil,
        windowTitle: String? = nil,
        windowBounds: CGRect? = nil,
        scrollSignature: String? = nil,
        navEpoch: Int = 0
    ) {
        self.frontmostPID = frontmostPID
        self.frontmostAppName = frontmostAppName
        self.targetPID = targetPID
        self.targetAppName = targetAppName
        self.cropped = cropped
        self.windowNumber = windowNumber
        self.windowTitle = windowTitle
        self.windowBounds = windowBounds
        self.scrollSignature = scrollSignature
        self.navEpoch = navEpoch
    }
}

public enum ShotFreshnessResult: Equatable, Sendable {
    case fresh
    case stale(reason: String)

    public var isFresh: Bool {
        if case .fresh = self { return true }
        return false
    }

    public var staleReason: String? {
        if case .stale(let r) = self { return r }
        return nil
    }
}

/// Deterministic, zero-LLM guard that rejects stale `pointer` coordinates whenever the frontmost app,
/// navigation/scroll epoch, window identity/bounds/title, scroll offset, or visual luma layout changed.
public enum ShotFreshnessGuard {
    public static let maxWindowBoundsDriftPt: Double = 4.0

    public static func evaluate(
        captured: ShotScreenState,
        current: ShotScreenState,
        shotID: String,
        lastNavReason: String? = nil
    ) -> ShotFreshnessResult {
        // 1. Explicit navigation / app-switch / scroll mutation since capture.
        if current.navEpoch != captured.navEpoch {
            let cause = (lastNavReason?.isEmpty == false) ? lastNavReason! : "app switch, window focus, tab switch, or scroll"
            return .stale(reason: "Stale screenshot '\(shotID)': screen state changed (\(cause)) since capture.")
        }

        // 2. Frontmost application changed (e.g. captured Claude, then switched to Antigravity).
        if let capFront = captured.frontmostPID,
           let curFront = current.frontmostPID,
           curFront != capFront {
            // Allow only when an explicit off-frontmost window shot (`look_at_screen(app: X)`)
            // was taken while another app was frontmost, and now app X itself is frontmost.
            let activatedExplicitTarget = captured.cropped && captured.targetPID == curFront
            if !activatedExplicitTarget {
                let wasName = captured.frontmostAppName ?? captured.targetAppName ?? "pid \(capFront)"
                let nowName = current.frontmostAppName ?? "pid \(curFront)"
                return .stale(reason: "Stale screenshot '\(shotID)': captured while '\(wasName)' was frontmost, but '\(nowName)' is frontmost now.")
            }
        }

        // 3. Window vanished, switched to a different window of the same app, moved/resized,
        //    changed title (tab/conversation/page navigation), or scrolled.
        let appLabel = captured.targetAppName ?? captured.frontmostAppName ?? "target app"
        if captured.cropped, captured.targetPID != nil, captured.windowBounds != nil, current.windowBounds == nil {
            return .stale(reason: "Stale screenshot '\(shotID)': target window of '\(appLabel)' is no longer on screen.")
        }

        if let capNum = captured.windowNumber, let curNum = current.windowNumber, capNum != curNum {
            return .stale(reason: "Stale screenshot '\(shotID)': active window of '\(appLabel)' switched to a different window.")
        }

        if let orig = captured.windowBounds, let cur = current.windowBounds {
            let drift = max(
                abs(Double(cur.origin.x) - Double(orig.origin.x)),
                max(
                    abs(Double(cur.origin.y) - Double(orig.origin.y)),
                    max(
                        abs(Double(cur.size.width) - Double(orig.size.width)),
                        abs(Double(cur.size.height) - Double(orig.size.height))
                    )
                )
            )
            if drift > maxWindowBoundsDriftPt {
                return .stale(reason: "Stale screenshot '\(shotID)': window moved or resized (\(Int(drift.rounded()))pt) since capture.")
            }
        }

        if let capTitle = captured.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !capTitle.isEmpty,
           let curTitle = current.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !curTitle.isEmpty,
           capTitle != curTitle {
            return .stale(reason: "Stale screenshot '\(shotID)': window title changed from \"\(capTitle.prefix(60))\" to \"\(curTitle.prefix(60))\".")
        }

        if let capScroll = captured.scrollSignature, !capScroll.isEmpty,
           let curScroll = current.scrollSignature, !curScroll.isEmpty,
           capScroll != curScroll {
            return .stale(reason: "Stale screenshot '\(shotID)': scroll position changed since capture.")
        }

        return .fresh
    }

    public static let defaultGridCols = 32
    public static let defaultGridRows = 20

    /// Computes a resolution-invariant area-averaged luma grid (`cols × rows`, default 32×20)
    /// from a 32-bit BGRA pixel buffer. Unlike single-pixel point sampling, area averaging keeps
    /// high-contrast text/UI windows invariant across capture scales (e.g. 1280px vs 320px).
    public static func boxLumaGrid(
        bgraBytes: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        cols: Int = defaultGridCols,
        rows: Int = defaultGridRows
    ) -> [UInt8] {
        guard width > 0, height > 0, cols > 0, rows > 0 else { return [] }
        let p = bgraBytes.assumingMemoryBound(to: UInt8.self)
        var out = [UInt8](repeating: 0, count: cols * rows)
        // Large cells are sampled at most 4 px apart. Wider steps can fall into the rhythm of lines of text, and the same screen then looks
        // changed at another size.
        let yStep = min(4, max(1, (height / rows) / 8))
        let xStep = min(4, max(1, (width / cols) / 8))

        for r in 0..<rows {
            let y0 = (r * height) / rows
            let y1 = max(y0 + 1, ((r + 1) * height) / rows)
            for c in 0..<cols {
                let x0 = (c * width) / cols
                let x1 = max(x0 + 1, ((c + 1) * width) / cols)
                var sum = 0
                var count = 0
                var y = y0
                while y < y1 {
                    let rowPtr = p + y * bytesPerRow
                    var x = x0
                    while x < x1 {
                        let o = x * 4
                        sum += (Int(rowPtr[o]) * 29 + Int(rowPtr[o + 1]) * 150 + Int(rowPtr[o + 2]) * 77) >> 8
                        count += 1
                        x += xStep
                    }
                    y += yStep
                }
                out[r * cols + c] = count > 0 ? UInt8(clamping: sum / count) : 0
            }
        }
        return out
    }

    /// Compares two equal-sized area-averaged luma grids (default 32×20) to detect silent visual
    /// layout shifts (modals, scrolled web content, newly streamed blocks moving the target) while
    /// tolerating capture-scale differences, blinking cursors, clock ticks, and subtle hover flicker.
    public static func compareLumaGrids(
        before: [UInt8],
        after: [UInt8],
        cols: Int = defaultGridCols,
        rows: Int = defaultGridRows,
        shotID: String,
        normPoint: (x: Double, y: Double),
        destNormPoint: (x: Double, y: Double)? = nil,
        pixelThreshold: Int = 22,
        maxGlobalChangedFraction: Double = 0.22,
        maxLocalChangedFraction: Double = 0.50,
        localRadiusNorm: Double = 65.0
    ) -> ShotFreshnessResult {
        let total = cols * rows
        guard total > 0, before.count == total, after.count == total else {
            return .fresh
        }

        var globalChanged = 0
        for i in 0..<total where abs(Int(before[i]) - Int(after[i])) > pixelThreshold {
            globalChanged += 1
        }
        let globalFrac = Double(globalChanged) / Double(total)
        if globalFrac > maxGlobalChangedFraction {
            let pct = Int((globalFrac * 100.0).rounded())
            return .stale(reason: "Stale screenshot '\(shotID)': screen visuals changed significantly (\(pct)% of frame) since capture.")
        }

        let pointsToCheck: [(label: String, pt: (x: Double, y: Double))] =
            destNormPoint.map { [("target", normPoint), ("drag destination", $0)] } ?? [("target", normPoint)]

        for item in pointsToCheck {
            let minX = max(0.0, item.pt.x - localRadiusNorm)
            let maxX = min(1000.0, item.pt.x + localRadiusNorm)
            let minY = max(0.0, item.pt.y - localRadiusNorm)
            let maxY = min(1000.0, item.pt.y + localRadiusNorm)
            let c0 = max(0, min(cols - 1, Int((minX / 1000.0 * Double(cols)).rounded(.down))))
            let c1 = max(c0, min(cols - 1, Int((maxX / 1000.0 * Double(cols)).rounded(.up))))
            let r0 = max(0, min(rows - 1, Int((minY / 1000.0 * Double(rows)).rounded(.down))))
            let r1 = max(r0, min(rows - 1, Int((maxY / 1000.0 * Double(rows)).rounded(.up))))

            var patchTotal = 0
            var patchChanged = 0
            for r in r0...r1 {
                let base = r * cols
                for c in c0...c1 {
                    patchTotal += 1
                    let idx = base + c
                    if abs(Int(before[idx]) - Int(after[idx])) > pixelThreshold {
                        patchChanged += 1
                    }
                }
            }
            if patchTotal > 0 {
                let localFrac = Double(patchChanged) / Double(patchTotal)
                if localFrac > maxLocalChangedFraction {
                    let pct = Int((localFrac * 100.0).rounded())
                    return .stale(reason: "Stale screenshot '\(shotID)': \(item.label) region around (\(Int(item.pt.x)),\(Int(item.pt.y))) changed visually (\(pct)%) since capture.")
                }
            }
        }

        return .fresh
    }
}
