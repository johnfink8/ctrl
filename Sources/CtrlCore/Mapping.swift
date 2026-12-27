import Foundation

/// A display (or cropped region) in Quartz global points: origin at the main display's
/// top-left, Y down, secondary displays offset by their bounds origin (can be negative).
public struct DisplayGeometry: Equatable, Sendable, Codable {
    public var id: UInt32
    public var x: Double
    public var y: Double
    public var widthPt: Double
    public var heightPt: Double
    public var scale: Double

    public init(id: UInt32, x: Double, y: Double, widthPt: Double, heightPt: Double, scale: Double) {
        self.id = id
        self.x = x
        self.y = y
        self.widthPt = widthPt
        self.heightPt = heightPt
        self.scale = scale
    }

    public func contains(_ gx: Double, _ gy: Double) -> Bool {
        gx >= x && gx < x + widthPt && gy >= y && gy < y + heightPt
    }

    /// Convert a Quartz global point (top-left origin) to AppKit screen
    /// coordinates (bottom-left origin of the main display).
    public static func quartzToAppKit(_ gx: Double, _ gy: Double, mainHeight: Double) -> (Double, Double) {
        (gx, mainHeight - gy)
    }
}

/// Screenshot pixels / `norm1000` <-> Quartz global points.
/// Retina is handled by mapping to points, never backing pixels.
public struct Mapping: Equatable, Sendable {
    public var shotW: Int
    public var shotH: Int
    public var display: DisplayGeometry

    public init(shotW: Int, shotH: Int, display: DisplayGeometry) {
        self.shotW = max(1, shotW)
        self.shotH = max(1, shotH)
        self.display = display
    }

    /// Size of a frame in pixels, shrunk if its long edge is longer than `maxEdge`.
    public static func frameSize(widthPt: Double, heightPt: Double, scale: Double, maxEdge: Int?) -> (Int, Int) {
        let pw = widthPt * scale
        let ph = heightPt * scale
        let long = max(pw, ph)
        let k = min(1, maxEdge.map { Double($0) / long } ?? 1)
        return (max(1, Int((pw * k).rounded())), max(1, Int((ph * k).rounded())))
    }

    /// Screenshot pixel -> Quartz global point.
    public func toGlobal(_ x: Double, _ y: Double) -> (x: Double, y: Double) {
        let cx = min(max(x, 0), Double(shotW - 1))
        let cy = min(max(y, 0), Double(shotH - 1))
        let gx = display.x + (cx + 0.5) * display.widthPt / Double(shotW)
        let gy = display.y + (cy + 0.5) * display.heightPt / Double(shotH)
        return ((gx * 10).rounded() / 10, (gy * 10).rounded() / 10)
    }

    /// Normalized `0..1000` visual grounding coordinate -> Quartz global point.
    /// Empirically verified at 0.3–4.8 px accuracy with `qwen4-35b-a3b`.
    public func norm1000ToGlobal(_ nx: Double, _ ny: Double) -> (x: Double, y: Double) {
        let cx = min(max(nx, 0), 1000) / 1000.0
        let cy = min(max(ny, 0), 1000) / 1000.0
        let gx = display.x + cx * display.widthPt
        let gy = display.y + cy * display.heightPt
        return ((gx * 10).rounded() / 10, (gy * 10).rounded() / 10)
    }

    /// Normalized `0..1000` -> screenshot pixel coordinate.
    public func norm1000ToShot(_ nx: Double, _ ny: Double) -> (x: Double, y: Double) {
        let cx = min(max(nx, 0), 1000) / 1000.0
        let cy = min(max(ny, 0), 1000) / 1000.0
        return (cx * Double(shotW), cy * Double(shotH))
    }

    /// Global point -> normalized `0..1000`, or nil if outside this display/region.
    public func globalToNorm1000(_ gx: Double, _ gy: Double) -> (x: Int, y: Int)? {
        let lx = gx - display.x
        let ly = gy - display.y
        guard lx >= 0, lx <= display.widthPt, ly >= 0, ly <= display.heightPt else { return nil }
        let nx = Int(((lx / display.widthPt) * 1000.0).rounded())
        let ny = Int(((ly / display.heightPt) * 1000.0).rounded())
        return (min(max(nx, 0), 1000), min(max(ny, 0), 1000))
    }

    /// Global point -> screenshot pixel, or nil if not on this display/region.
    public func toShot(_ gx: Double, _ gy: Double) -> (x: Int, y: Int)? {
        let lx = gx - display.x
        let ly = gy - display.y
        guard lx >= 0, lx < display.widthPt, ly >= 0, ly < display.heightPt else { return nil }
        return (Int(lx * Double(shotW) / display.widthPt), Int(ly * Double(shotH) / display.heightPt))
    }

    public func scaleDelta(_ dx: Double, _ dy: Double) -> (Double, Double) {
        (dx * display.widthPt / Double(shotW), dy * display.heightPt / Double(shotH))
    }
}

/// One of an app's windows on the screen.
public struct AppWindow: Equatable, Sendable {
    public var frame: CGRect
    public var layer: Int
    public var title: String

    public init(frame: CGRect, layer: Int = 0, title: String = "") {
        self.frame = frame
        self.layer = layer
        self.title = title
    }
}

/// Pure geometry helpers for window cropping, masking, and stacking checks.
public enum CaptureGeometry {
    /// Which of an app's windows, front to back, is the one in use, and which are menus and pop-ups over it.
    /// `focus` is the frame of the window with the focus, if known. Pop-ups have no title, so without it the first window with one is taken.
    public static func windowInUse(_ windows: [AppWindow], focus: CGRect?) -> (window: Int, popUps: [Int])? {
        let normal = windows.indices.filter { windows[$0].layer == 0 }
        let real = normal.filter { windows[$0].frame.width >= 64 && windows[$0].frame.height >= 64 }
        func near(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
        }
        guard let main = focus.flatMap({ focus in normal.first { near(windows[$0].frame, focus) } })
            ?? real.first(where: { !windows[$0].title.isEmpty }) ?? real.first ?? normal.first else { return nil }
        let popUps = windows.indices.filter { other in
            let window = windows[other]
            return other != main && window.frame.intersects(windows[main].frame)
                && (window.layer > 0 || (other < main && window.title.isEmpty))
        }
        return (main, popUps)
    }

    /// Bounding box of an app's windows grown by `pad` points, rounded outward and clipped to `display`.
    public static func cropRegion(
        windows: [(x: Double, y: Double, w: Double, h: Double)],
        display d: DisplayGeometry,
        pad: Double = 8
    ) -> DisplayGeometry? {
        var x0 = Double.infinity, y0 = Double.infinity
        var x1 = -Double.infinity, y1 = -Double.infinity
        for r in windows where r.w >= 8 && r.h >= 8 {
            x0 = min(x0, r.x)
            y0 = min(y0, r.y)
            x1 = max(x1, r.x + r.w)
            y1 = max(y1, r.y + r.h)
        }
        guard x1 > x0, y1 > y0 else { return nil }
        let cx0 = max(d.x, (x0 - pad).rounded(.down))
        let cy0 = max(d.y, (y0 - pad).rounded(.down))
        let cx1 = min(d.x + d.widthPt, (x1 + pad).rounded(.up))
        let cy1 = min(d.y + d.heightPt, (y1 + pad).rounded(.up))
        guard cx1 - cx0 >= 16, cy1 - cy0 >= 16 else { return nil }
        return DisplayGeometry(id: d.id, x: cx0, y: cy0, widthPt: cx1 - cx0, heightPt: cy1 - cy0, scale: d.scale)
    }

    /// Frame-pixel rectangles `[x, y, w, h]` of windows clipped to the frame.
    public static func maskRects(
        windows: [(x: Double, y: Double, w: Double, h: Double)],
        mapping m: Mapping
    ) -> [[Int]] {
        let d = m.display
        var out: [[Int]] = []
        for r in windows {
            let x0 = max(r.x, d.x), y0 = max(r.y, d.y)
            let x1 = min(r.x + r.w, d.x + d.widthPt), y1 = min(r.y + r.h, d.y + d.heightPt)
            guard x1 > x0, y1 > y0 else { continue }
            let sx = Double(m.shotW) / d.widthPt, sy = Double(m.shotH) / d.heightPt
            let px = Int(((x0 - d.x) * sx).rounded(.down))
            let py = Int(((y0 - d.y) * sy).rounded(.down))
            let pw = min(m.shotW - px, Int(((x1 - x0) * sx).rounded(.up)))
            let ph = min(m.shotH - py, Int(((y1 - y0) * sy).rounded(.up)))
            if pw > 0, ph > 0 { out.append([px, py, pw, ph]) }
        }
        return out
    }

    /// Returns `true` for window layers that genuinely receive/occlude user clicks:
    /// normal app windows (`layer == 0`), floating panels/modals/sheets (`1..<20`), and
    /// non-system app popup menus (`layer == 101`). Filters out desktop/widget layers (`< 0`)
    /// and macOS system overlays (`layer >= 20`, such as the Dock's invisible full-screen layer-20
    /// overlay, Menubar layer 24, Control Center layer 25, and Window Server indicators).
    public static func isOccludingLayer(layer: Int, owner: String?) -> Bool {
        if layer < 0 { return false }
        let ownerLower = (owner ?? "").lowercased()
        let systemOverlayOwners: Set<String> = ["dock", "window server", "control center", "notification center", "wallpaper"]
        if layer == 0 {
            return !systemOverlayOwners.contains(ownerLower)
        }
        if layer > 0 && layer < 20 {
            return !systemOverlayOwners.contains(ownerLower)
        }
        if layer == 101 {
            return !systemOverlayOwners.contains(ownerLower)
        }
        return false
    }

    /// First pointer event that would land off the target window stack.
    public static func offTarget(
        _ planned: [OSEvent],
        stack: [StackedWindow],
        pointer: (x: Double, y: Double)
    ) -> (point: (x: Double, y: Double), blocker: StackedWindow?)? {
        for e in planned {
            let p: (x: Double, y: Double)
            switch e.kind {
            case .mouseDown, .mouseUp, .scroll:
                if let x = e.x, let y = e.y {
                    p = (x, y)
                } else if e.kind == .mouseDown {
                    p = pointer
                } else {
                    continue
                }
            default:
                continue
            }
            let top = stack.first(where: { $0.contains(p.x, p.y) })
            if top?.isTarget != true { return (p, top) }
        }
        return nil
    }
}

/// One on-screen window in front-to-back order (Quartz global points).
public struct StackedWindow: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double
    public var isTarget: Bool
    public var owner: String?

    public init(x: Double, y: Double, w: Double, h: Double, isTarget: Bool, owner: String? = nil) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.isTarget = isTarget
        self.owner = owner
    }

    public func contains(_ px: Double, _ py: Double) -> Bool {
        px >= x && px < x + w && py >= y && py < y + h
    }
}

/// A process instance: pid plus kernel start time so PID reuse can never spoof identity.
public struct ProcessIdentity: Hashable, Sendable {
    public var pid: Int32
    public var startSec: Int
    public var startUsec: Int

    public init(pid: Int32, startSec: Int, startUsec: Int) {
        self.pid = pid
        self.startSec = startSec
        self.startUsec = startUsec
    }

    public static func stillBound(_ bound: ProcessIdentity, current: ProcessIdentity?) -> Bool {
        current == bound
    }
}
