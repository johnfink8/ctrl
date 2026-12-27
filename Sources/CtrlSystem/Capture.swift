import AppKit
import CoreImage
import CoreMedia
import CryptoKit
import CtrlCore
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

public enum CaptureScope: Equatable, Sendable {
    /// Crop to the frontmost non-self app's windows (fallback to main display if none).
    case frontmostWindow
    /// Crop to a specific running app's windows.
    case appWindow(pid: pid_t)
    /// Whole display (nil = main display).
    case display(CGDirectDisplayID?)
    /// Specific global Quartz-point rectangle (intersects the display containing its center).
    case region(CGRect)
}

public enum CaptureFormat: String, Equatable, Sendable {
    case jpeg
    case png
}

public struct NormalizedCropRect: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double

    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }
}

public struct ScreenCaptureResult: Sendable {
    public var jpeg: Data
    public var png: Data?
    public var width: Int
    public var height: Int
    /// Area shown in Quartz global points (either cropped window/region bounds or full display).
    public var region: DisplayGeometry
    public var cropped: Bool
    /// Quantized luma SHA-256 hex digest for unchanged-screen image reuse.
    public var frameHash: String
    /// 256×160 luma grid sampled directly from the captured pixel buffer for stale-coordinate visual checks.
    public var lumaGrid: [UInt8]?
    public var redactedFieldCount: Int
    public var captureMs: Double

    public var mapping: Mapping {
        Mapping(shotW: width, shotH: height, display: region)
    }
}

public enum CaptureError: Error, CustomStringConvertible, Equatable, Sendable {
    case noPermission
    case noDisplay
    case noAppWindow(pid_t)
    case invalidCrop(String)
    case captureFailed(String)
    case jpegEncodeFailed
    case pngEncodeFailed

    public var description: String {
        switch self {
        case .noPermission:
            return "Screen Recording permission is required (System Settings > Privacy & Security > Screen & System Audio Recording)"
        case .noDisplay:
            return "No active display available for ScreenCaptureKit"
        case .noAppWindow(let pid):
            return "No capturable on-screen window found for pid \(pid)"
        case .invalidCrop(let detail):
            return "Invalid capture crop region: \(detail)"
        case .captureFailed(let detail):
            return "Screen capture failed: \(detail)"
        case .jpegEncodeFailed:
            return "Failed to encode captured frame as JPEG"
        case .pngEncodeFailed:
            return "Failed to encode captured frame as PNG"
        }
    }
}

/// On-demand ScreenCaptureKit capturer with active-window cropping,
/// `AXSecureTextField` redaction, and luma frame hashing for cached-image reuse.
public final class ScreenCapturer: @unchecked Sendable {
    private let ciContext = CIContext(options: [.cacheIntermediates: false])

    public init() {}

    public static var hasPermission: Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Registers `ctrl` in System Settings > Screen & System Audio Recording and shows the
    /// native macOS permission prompt if not yet decided.
    @discardableResult
    public static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// Strictly validates a `norm1000` (0..1000) crop box and converts it into a pixel `CGRect`
    /// in top-left image coordinates (`CGImage.cropping(to:)`).
    public static func cropNormalizedRect(
        imageWidth: Int,
        imageHeight: Int,
        crop: NormalizedCropRect
    ) throws -> CGRect {
        guard crop.x.isFinite, crop.y.isFinite, crop.w.isFinite, crop.h.isFinite else {
            throw CaptureError.invalidCrop("x, y, w, h must be finite numbers.")
        }
        guard (0.0...1000.0).contains(crop.x), (0.0...1000.0).contains(crop.y),
              crop.w > 0, crop.h > 0,
              crop.x + crop.w <= 1000.001, crop.y + crop.h <= 1000.001 else {
            throw CaptureError.invalidCrop("norm1000 rect (\(crop.x), \(crop.y), \(crop.w)x\(crop.h)) must fit within 0...1000 with w > 0, h > 0.")
        }
        let px = Int((crop.x / 1000.0 * Double(imageWidth)).rounded(.down))
        let py = Int((crop.y / 1000.0 * Double(imageHeight)).rounded(.down))
        let pw = max(1, min(imageWidth - px, Int((crop.w / 1000.0 * Double(imageWidth)).rounded())))
        let ph = max(1, min(imageHeight - py, Int((crop.h / 1000.0 * Double(imageHeight)).rounded())))
        guard pw >= 1, ph >= 1, px >= 0, py >= 0, px + pw <= imageWidth, py + ph <= imageHeight else {
            throw CaptureError.invalidCrop("Computed pixel crop (\(px),\(py) \(pw)x\(ph)) is outside \(imageWidth)x\(imageHeight).")
        }
        return CGRect(x: px, y: py, width: pw, height: ph)
    }

    public func capture(
        scope: CaptureScope = .frontmostWindow,
        maxEdge: Int? = nil,
        format: CaptureFormat = .jpeg,
        jpegQuality: Double = 0.78,
        cropNorm1000: NormalizedCropRect? = nil,
        redactSecureFields: Bool = true,
        showsPointer: Bool = false,
        excludedBundleIDs: [String] = []
    ) async throws -> ScreenCaptureResult {
        guard Self.hasPermission else { throw CaptureError.noPermission }
        if let cropNorm1000 {
            _ = try Self.cropNormalizedRect(imageWidth: 1000, imageHeight: 1000, crop: cropNorm1000)
        }
        let start = DispatchTime.now().uptimeNanoseconds

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let ownPID = ProcessInfo.processInfo.processIdentifier

        var targetPID: pid_t?
        var requestedDisplayID: CGDirectDisplayID = CGMainDisplayID()
        var explicitRegionRect: CGRect?

        switch scope {
        case .frontmostWindow:
            if let front = Apps.frontmost, front.processIdentifier != ownPID {
                targetPID = front.processIdentifier
            }
        case .appWindow(let pid):
            targetPID = pid
        case .display(let id):
            if let id { requestedDisplayID = id }
        case .region(let rect):
            guard rect.width >= 2, rect.height >= 2,
                  rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.width.isFinite, rect.height.isFinite else {
                throw CaptureError.invalidCrop("Region rect must be at least 2x2 pt.")
            }
            explicitRegionRect = rect
            let center = CGPoint(x: rect.midX, y: rect.midY)
            if let d = content.displays.first(where: { $0.frame.contains(center) }) ??
                       content.displays.first(where: { $0.frame.intersects(rect) }) {
                requestedDisplayID = d.displayID
            }
        }

        // If targeting an app, locate the display containing its frontmost normal window.
        if let pid = targetPID,
           let w = content.windows.first(where: { $0.owningApplication?.processID == pid && $0.isOnScreen && $0.windowLayer == 0 }),
           let d = content.displays.first(where: { $0.frame.contains(CGPoint(x: w.frame.midX, y: w.frame.midY)) }) {
            requestedDisplayID = d.displayID
        }

        guard let scDisplay = content.displays.first(where: { $0.displayID == requestedDisplayID }) ?? content.displays.first else {
            throw CaptureError.noDisplay
        }

        let fullDisplay = Displays.geometry(for: scDisplay.displayID)
        var area = fullDisplay
        var cropped = false
        let filter: SCContentFilter
        var useSourceRect = false

        // #12: When capturing a specific named app window, use `SCContentFilter(desktopIndependentWindow:)`
        // so we capture that app's own window buffer even if another window currently covers it on screen.
        if case .appWindow(let pid) = scope {
            let candidateWin = content.windows.first {
                $0.owningApplication?.processID == pid && $0.isOnScreen && $0.windowLayer == 0 &&
                $0.frame.width > 50 && $0.frame.height > 50
            } ?? content.windows.first {
                $0.owningApplication?.processID == pid && $0.windowLayer == 0 &&
                $0.frame.width > 50 && $0.frame.height > 50
            }
            guard let scWin = candidateWin else {
                throw CaptureError.noAppWindow(pid)
            }
            area = DisplayGeometry(
                id: fullDisplay.id,
                x: Double(scWin.frame.origin.x),
                y: Double(scWin.frame.origin.y),
                widthPt: Double(scWin.frame.size.width),
                heightPt: Double(scWin.frame.size.height),
                scale: fullDisplay.scale
            )
            cropped = true
            filter = SCContentFilter(desktopIndependentWindow: scWin)
        } else {
            if let rect = explicitRegionRect {
                let displayRect = CGRect(x: fullDisplay.x, y: fullDisplay.y, width: fullDisplay.widthPt, height: fullDisplay.heightPt)
                let clipped = rect.intersection(displayRect)
                guard !clipped.isNull, clipped.width >= 2, clipped.height >= 2 else {
                    throw CaptureError.invalidCrop("Requested region does not intersect the active display.")
                }
                area = DisplayGeometry(
                    id: fullDisplay.id,
                    x: Double(clipped.origin.x),
                    y: Double(clipped.origin.y),
                    widthPt: Double(clipped.width),
                    heightPt: Double(clipped.height),
                    scale: fullDisplay.scale
                )
                cropped = true
                useSourceRect = true
            } else if let pid = targetPID {
                // Finding #10: Crop strictly to the app's frontmost active window (not the union of all windows).
                if let activeWin = Apps.activeWindowBounds(pid: pid),
                   let crop = CaptureGeometry.cropRegion(windows: [activeWin], display: fullDisplay, pad: 8) {
                    area = crop
                    cropped = (area != fullDisplay)
                    useSourceRect = cropped
                }
            }

            let excludedApps = content.applications.filter { app in
                if app.processID == ownPID { return true }
                return SafetyGate.isExcluded(
                    bundleID: app.bundleIdentifier,
                    appName: app.applicationName,
                    excludedBundleIDs: excludedBundleIDs
                )
            }
            filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])
        }

        let cfg = SCStreamConfiguration()
        let (w, h) = Mapping.frameSize(widthPt: area.widthPt, heightPt: area.heightPt, scale: area.scale, maxEdge: maxEdge)
        cfg.width = w
        cfg.height = h
        if useSourceRect {
            cfg.sourceRect = CGRect(x: area.x - fullDisplay.x, y: area.y - fullDisplay.y, width: area.widthPt, height: area.heightPt)
        }
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = showsPointer

        let sampleBuffer: CMSampleBuffer
        do {
            sampleBuffer = try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: cfg)
        } catch {
            throw CaptureError.captureFailed(error.localizedDescription)
        }

        guard let pb = sampleBuffer.imageBuffer else {
            throw CaptureError.captureFailed("empty imageBuffer from SCScreenshotManager")
        }

        let pbW = CVPixelBufferGetWidth(pb)
        let pbH = CVPixelBufferGetHeight(pb)
        let lumaGrid: [UInt8]? = (cropNorm1000 == nil) ? Self.lumaGrid(from: pb) : nil

        // Best-effort secure field redaction when Accessibility is granted.
        var secureRects: [CGRect] = []
        if redactSecureFields && AXPermission.trusted {
            let scanPID = targetPID ?? Apps.frontmost?.processIdentifier
            if let scanPID, scanPID != ownPID {
                secureRects = AXSearch.secureFieldFrames(pid: scanPID)
            }
        }

        var ciImage = CIImage(cvPixelBuffer: pb)
        if !secureRects.isEmpty {
            ciImage = Self.redacted(ciImage, fields: secureRects, width: pbW, height: pbH, area: area)
        }

        guard var cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else {
            throw CaptureError.jpegEncodeFailed
        }

        var finalW = pbW
        var finalH = pbH
        var finalArea = area
        var finalCropped = cropped
        if let cropNorm1000 {
            let pxRect = try Self.cropNormalizedRect(imageWidth: cgImage.width, imageHeight: cgImage.height, crop: cropNorm1000)
            guard let sub = cgImage.cropping(to: pxRect) else {
                throw CaptureError.invalidCrop("CGImage.cropping failed for \(pxRect).")
            }
            cgImage = sub
            finalW = sub.width
            finalH = sub.height
            finalArea = DisplayGeometry(
                id: area.id,
                x: area.x + (cropNorm1000.x / 1000.0) * area.widthPt,
                y: area.y + (cropNorm1000.y / 1000.0) * area.heightPt,
                widthPt: (cropNorm1000.w / 1000.0) * area.widthPt,
                heightPt: (cropNorm1000.h / 1000.0) * area.heightPt,
                scale: area.scale
            )
            finalCropped = true
        }

        let jpegData: Data
        let pngData: Data?
        switch format {
        case .jpeg:
            guard let j = Self.encodeJPEG(cgImage, quality: jpegQuality) else {
                throw CaptureError.jpegEncodeFailed
            }
            jpegData = j
            pngData = nil
        case .png:
            guard let p = Self.encodePNG(cgImage) else {
                throw CaptureError.pngEncodeFailed
            }
            pngData = p
            jpegData = Data()
        }

        let hashSource = pngData ?? jpegData
        let digest = SHA256.hash(data: hashSource)
        let frameHash = digest.prefix(12).map { String(format: "%02x", $0) }.joined()

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000.0
        return ScreenCaptureResult(
            jpeg: jpegData,
            png: pngData,
            width: finalW,
            height: finalH,
            region: finalArea,
            cropped: finalCropped,
            frameHash: frameHash,
            lumaGrid: lumaGrid,
            redactedFieldCount: secureRects.count,
            captureMs: (elapsedMs * 10).rounded() / 10
        )
    }

    /// Lightweight low-resolution capture returning only the 256×160 `FrameGate` luma grid (no JPEG/PNG encode)
    /// for sub-25ms visual staleness verification before executing `pointer` clicks.
    public func captureLumaGrid(
        scope: CaptureScope,
        maxEdge: Int = 320,
        excludedBundleIDs: [String] = []
    ) async -> [UInt8]? {
        await captureGrid(
            scope: scope, maxEdge: maxEdge, cols: ShotFreshnessGuard.defaultGridCols, rows: ShotFreshnessGuard.defaultGridRows, excludedBundleIDs: excludedBundleIDs
        )?.cells
    }

    /// Like `captureLumaGrid`, but finer and with the area it shows, to tell whether a click had an effect.
    public func captureLook(scope: CaptureScope, excludedBundleIDs: [String]) async -> ScreenReaction.Look? {
        await captureGrid(scope: scope, maxEdge: 640, cols: ScreenReaction.columns, rows: ScreenReaction.rows, excludedBundleIDs: excludedBundleIDs)
    }

    private func captureGrid(scope: CaptureScope, maxEdge: Int, cols: Int, rows: Int, excludedBundleIDs: [String]) async -> ScreenReaction.Look? {
        guard Self.hasPermission else { return nil }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
            return nil
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var targetPID: pid_t?
        var requestedDisplayID: CGDirectDisplayID = CGMainDisplayID()
        var explicitRegionRect: CGRect?

        switch scope {
        case .frontmostWindow:
            if let front = Apps.frontmost, front.processIdentifier != ownPID {
                targetPID = front.processIdentifier
            }
        case .appWindow(let pid):
            targetPID = pid
        case .display(let id):
            if let id { requestedDisplayID = id }
        case .region(let rect):
            explicitRegionRect = rect
            let center = CGPoint(x: rect.midX, y: rect.midY)
            if let d = content.displays.first(where: { $0.frame.contains(center) }) ??
                       content.displays.first(where: { $0.frame.intersects(rect) }) {
                requestedDisplayID = d.displayID
            }
        }

        if let pid = targetPID,
           let w = content.windows.first(where: { $0.owningApplication?.processID == pid && $0.isOnScreen && $0.windowLayer == 0 }),
           let d = content.displays.first(where: { $0.frame.contains(CGPoint(x: w.frame.midX, y: w.frame.midY)) }) {
            requestedDisplayID = d.displayID
        }
        guard let scDisplay = content.displays.first(where: { $0.displayID == requestedDisplayID }) ?? content.displays.first else {
            return nil
        }

        let fullDisplay = Displays.geometry(for: scDisplay.displayID)
        var area = fullDisplay
        var useSourceRect = false
        let filter: SCContentFilter

        if case .appWindow(let pid) = scope {
            let candidateWin = content.windows.first {
                $0.owningApplication?.processID == pid && $0.isOnScreen && $0.windowLayer == 0 &&
                $0.frame.width > 50 && $0.frame.height > 50
            } ?? content.windows.first {
                $0.owningApplication?.processID == pid && $0.windowLayer == 0 &&
                $0.frame.width > 50 && $0.frame.height > 50
            }
            guard let scWin = candidateWin else { return nil }
            area = DisplayGeometry(
                id: fullDisplay.id,
                x: Double(scWin.frame.origin.x),
                y: Double(scWin.frame.origin.y),
                widthPt: Double(scWin.frame.size.width),
                heightPt: Double(scWin.frame.size.height),
                scale: fullDisplay.scale
            )
            filter = SCContentFilter(desktopIndependentWindow: scWin)
        } else {
            if let rect = explicitRegionRect {
                let displayRect = CGRect(x: fullDisplay.x, y: fullDisplay.y, width: fullDisplay.widthPt, height: fullDisplay.heightPt)
                let clipped = rect.intersection(displayRect)
                guard !clipped.isNull, clipped.width >= 2, clipped.height >= 2 else { return nil }
                area = DisplayGeometry(
                    id: fullDisplay.id,
                    x: Double(clipped.origin.x),
                    y: Double(clipped.origin.y),
                    widthPt: Double(clipped.width),
                    heightPt: Double(clipped.height),
                    scale: fullDisplay.scale
                )
                useSourceRect = true
            } else if let pid = targetPID,
                      let activeWin = Apps.activeWindowBounds(pid: pid),
                      let crop = CaptureGeometry.cropRegion(windows: [activeWin], display: fullDisplay, pad: 8) {
                area = crop
                useSourceRect = (area != fullDisplay)
            }
            let excludedApps = content.applications.filter { app in
                if app.processID == ownPID { return true }
                return SafetyGate.isExcluded(bundleID: app.bundleIdentifier, appName: app.applicationName, excludedBundleIDs: excludedBundleIDs)
            }
            filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])
        }

        let cfg = SCStreamConfiguration()
        let (w, h) = Mapping.frameSize(widthPt: area.widthPt, heightPt: area.heightPt, scale: area.scale, maxEdge: max(256, maxEdge))
        cfg.width = w
        cfg.height = h
        if useSourceRect {
            cfg.sourceRect = CGRect(x: area.x - fullDisplay.x, y: area.y - fullDisplay.y, width: area.widthPt, height: area.heightPt)
        }
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = false

        guard let sampleBuffer = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: cfg),
              let pb = sampleBuffer.imageBuffer else {
            return nil
        }
        return Self.lumaGrid(from: pb, cols: cols, rows: rows).map { ScreenReaction.Look(cells: $0, area: area) }
    }

    public static func lumaGrid(
        from pb: CVPixelBuffer, cols: Int = ShotFreshnessGuard.defaultGridCols, rows: Int = ShotFreshnessGuard.defaultGridRows
    ) -> [UInt8]? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        return ShotFreshnessGuard.boxLumaGrid(
            bgraBytes: base,
            width: CVPixelBufferGetWidth(pb),
            height: CVPixelBufferGetHeight(pb),
            bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
            cols: cols,
            rows: rows
        )
    }

    public static func redacted(_ img: CIImage, fields: [CGRect], width: Int, height: Int, area: DisplayGeometry) -> CIImage {
        guard !fields.isEmpty, area.widthPt > 0, area.heightPt > 0 else { return img }
        let sx = Double(width) / area.widthPt
        let sy = Double(height) / area.heightPt
        var out = img
        for f in fields where f.size.width > 0 && f.size.height > 0 {
            let top = (Double(f.minY) - area.y) * sy
            let px = CGRect(
                x: (Double(f.minX) - area.x) * sx,
                y: Double(height) - top - Double(f.height) * sy,
                width: Double(f.width) * sx,
                height: Double(f.height) * sy
            )
            let r = px.insetBy(dx: -2, dy: -2).integral.intersection(img.extent)
            if !r.isNull && !r.isEmpty {
                out = CIImage(color: .black).cropped(to: r).composited(over: out)
            }
        }
        return out
    }

    public static func encodeJPEG(_ cg: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? (data as Data) : nil
    }

    public static func encodePNG(_ cg: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        return CGImageDestinationFinalize(dest) ? (data as Data) : nil
    }
}
