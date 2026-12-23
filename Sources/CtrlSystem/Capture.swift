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
}

public struct ScreenCaptureResult: Sendable {
    public var jpeg: Data
    public var width: Int
    public var height: Int
    /// Area shown in Quartz global points (either cropped window bounds or full display).
    public var region: DisplayGeometry
    public var cropped: Bool
    /// Quantized luma SHA-256 hex digest for unchanged-screen image reuse.
    public var frameHash: String
    public var redactedFieldCount: Int
    public var captureMs: Double

    public var mapping: Mapping {
        Mapping(shotW: width, shotH: height, display: region)
    }
}

public enum CaptureError: Error, CustomStringConvertible, Sendable {
    case noPermission
    case noDisplay
    case noAppWindow(pid_t)
    case captureFailed(String)
    case jpegEncodeFailed

    public var description: String {
        switch self {
        case .noPermission:
            return "Screen Recording permission is required (System Settings > Privacy & Security > Screen & System Audio Recording)"
        case .noDisplay:
            return "No active display available for ScreenCaptureKit"
        case .noAppWindow(let pid):
            return "No capturable on-screen window found for pid \(pid)"
        case .captureFailed(let detail):
            return "Screen capture failed: \(detail)"
        case .jpegEncodeFailed:
            return "Failed to encode captured frame as JPEG"
        }
    }
}

/// On-demand ScreenCaptureKit capturer with active-window cropping, Retina scaling (`maxEdge = 1280`),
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

    public func capture(
        scope: CaptureScope = .frontmostWindow,
        maxEdge: Int = 1280,
        jpegQuality: Double = 0.78,
        redactSecureFields: Bool = true,
        excludedBundleIDs: [String] = []
    ) async throws -> ScreenCaptureResult {
        guard Self.hasPermission else { throw CaptureError.noPermission }
        let start = DispatchTime.now().uptimeNanoseconds

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let ownPID = ProcessInfo.processInfo.processIdentifier

        var targetPID: pid_t?
        var requestedDisplayID: CGDirectDisplayID = CGMainDisplayID()

        switch scope {
        case .frontmostWindow:
            if let front = Apps.frontmost, front.processIdentifier != ownPID {
                targetPID = front.processIdentifier
            }
        case .appWindow(let pid):
            targetPID = pid
        case .display(let id):
            if let id { requestedDisplayID = id }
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
            if let pid = targetPID {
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
        cfg.showsCursor = false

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

        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent),
              let jpegData = Self.encodeJPEG(cgImage, quality: jpegQuality) else {
            throw CaptureError.jpegEncodeFailed
        }

        // Finding #9: Use an exact full-resolution SHA-256 digest of the encoded frame bytes
        // (< 0.5 ms) so small UI toggles/badges are never missed as "unchanged" by coarse 32x18 luma grids.
        let digest = SHA256.hash(data: jpegData)
        let frameHash = digest.prefix(12).map { String(format: "%02x", $0) }.joined()

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000.0
        return ScreenCaptureResult(
            jpeg: jpegData,
            width: pbW,
            height: pbH,
            region: area,
            cropped: cropped,
            frameHash: frameHash,
            redactedFieldCount: secureRects.count,
            captureMs: (elapsedMs * 10).rounded() / 10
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
}
