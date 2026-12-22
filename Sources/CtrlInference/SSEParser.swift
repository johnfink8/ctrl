import Foundation

/// Pure incremental Server-Sent Events (SSE) parser for OpenAI-compatible streaming responses.
/// Splits arbitrary UTF-8 byte/line chunks into complete `data:` payloads and detects `[DONE]`.
public struct SSEParser: Sendable {
    private var buffer = Data()
    private var currentDataLines: [String] = []

    public init() {}

    public enum Event: Equatable, Sendable {
        case data(String)
        case done
    }

    /// Feed raw bytes received from the HTTP stream and return any completed SSE events.
    public mutating func feed(_ chunk: Data) -> [Event] {
        buffer.append(chunk)
        var events: [Event] = []

        while let newlineIndex = buffer.firstIndex(of: 0x0A) { // '\n'
            var lineData = buffer[buffer.startIndex..<newlineIndex]
            buffer.removeSubrange(buffer.startIndex...newlineIndex)
            if lineData.last == 0x0D { // strip '\r'
                lineData = lineData.dropLast()
            }
            let line = String(decoding: lineData, as: UTF8.self)
            if let ev = processLine(line) {
                events.append(ev)
            }
        }
        return events
    }

    /// Flush any remaining buffered line at EOF.
    public mutating func finish() -> [Event] {
        var events: [Event] = []
        if !buffer.isEmpty {
            let line = String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            buffer.removeAll()
            if let ev = processLine(line) { events.append(ev) }
        }
        if let ev = flushCurrentEvent() { events.append(ev) }
        return events
    }

    private mutating func processLine(_ line: String) -> Event? {
        if line.isEmpty {
            return flushCurrentEvent()
        }
        if line.hasPrefix(":") {
            return nil // SSE comment / keepalive
        }
        if line.hasPrefix("data:") {
            var payload = String(line.dropFirst(5))
            if payload.hasPrefix(" ") { payload.removeFirst() }
            currentDataLines.append(payload)
        }
        return nil
    }

    private mutating func flushCurrentEvent() -> Event? {
        guard !currentDataLines.isEmpty else { return nil }
        let joined = currentDataLines.joined(separator: "\n")
        currentDataLines.removeAll(keepingCapacity: true)
        if joined.trimmingCharacters(in: .whitespacesAndNewlines) == "[DONE]" {
            return .done
        }
        return .data(joined)
    }
}
