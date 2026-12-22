import CoreGraphics
import CryptoKit
import Foundation

/// Dense 256×160 luma sample grid for cheap screen-change detection and unchanged-frame hashing.
/// Keeps `ctrl` from re-sending identical screenshots and busting `sfnx`'s 99% image KV cache.
public struct FrameGate: Sendable {
    public static let cols = 256
    public static let rows = 160
    public var threshold: Int
    public private(set) var last: [UInt8]?

    public init(threshold: Int = 6) {
        self.threshold = threshold
    }

    /// Sample a luma grid from 32-bit BGRA (or RGBA) pixels.
    public static func grid(bytes: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: cols * rows)
        let p = bytes.assumingMemoryBound(to: UInt8.self)
        let xs = (0..<cols).map { min(width - 1, ($0 * width + width / 2) / cols) * 4 }
        for r in 0..<rows {
            let row = p + min(height - 1, (r * height + height / 2) / rows) * bytesPerRow
            for c in 0..<cols {
                let o = xs[c]
                out[r * cols + c] = UInt8((Int(row[o]) * 29 + Int(row[o + 1]) * 150 + Int(row[o + 2]) * 77) >> 8)
            }
        }
        return out
    }

    /// Coarse quantized luma digest (bucketed to multiples of 8) so negligible compression/dither noise
    /// does not cause spurious frame-hash misses, while any real UI change alters the hash.
    public static func frameHash(of grid: [UInt8]) -> String {
        var quantized = [UInt8](repeating: 0, count: grid.count)
        for i in 0..<grid.count {
            quantized[i] = grid[i] & 0xF8
        }
        let digest = SHA256.hash(data: Data(quantized))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Feed a grid; returns `nil` when unchanged, else the changed rect `[x, y, w, h]`.
    public mutating func feed(_ grid: [UInt8], width: Int, height: Int) -> [Int]? {
        guard let prev = last, prev.count == grid.count else {
            last = grid
            return [0, 0, width, height]
        }
        var minC = Int.max, minR = Int.max, maxC = -1, maxR = -1
        for i in 0..<grid.count where abs(Int(grid[i]) - Int(prev[i])) > threshold {
            let r = i / Self.cols, c = i % Self.cols
            minC = min(minC, c); maxC = max(maxC, c)
            minR = min(minR, r); maxR = max(maxR, r)
        }
        guard maxC >= 0 else { return nil }
        last = grid
        let cw = Double(width) / Double(Self.cols)
        let rh = Double(height) / Double(Self.rows)
        let x = Int(Double(minC) * cw)
        let y = Int(Double(minR) * rh)
        return [x, y, Int(Double(maxC + 1) * cw) - x, Int(Double(maxR + 1) * rh) - y]
    }

    public mutating func reset() {
        last = nil
    }
}
