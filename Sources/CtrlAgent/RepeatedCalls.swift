import CtrlInference
import Foundation

/// Notices when the model asks for the same thing again and gets the same answer, so that it can be told. What to do
/// about it is up to the model.
struct RepeatedCalls {
    private var seen: [String: (result: String, times: Int)] = [:]

    mutating func note(_ call: ToolCall, result: DispatchOutcome) -> String? {
        let key = "\(call.name) \(call.rawArguments)"
        let result = Self.comparable(result)
        let times = seen[key].map { $0.result == result ? $0.times + 1 : 1 } ?? 1
        seen[key] = (result, times)
        guard times > 2 else { return nil }
        return "You have now made this exact call \(times) times in this request, with the same result each time."
    }

    /// The result without what differs every time: ids of tables and screenshots, and how long it took.
    private static func comparable(_ outcome: DispatchOutcome) -> String {
        if let hash = outcome.axTableHash { return hash }
        if outcome.reusedScreenshot { return "same screenshot" }
        guard var result = (try? JSONSerialization.jsonObject(with: Data(outcome.json.utf8))) as? [String: Any],
              result.removeValue(forKey: "duration_ms") != nil,
              let data = try? JSONSerialization.data(withJSONObject: result, options: .sortedKeys)
        else { return outcome.json }
        return String(decoding: data, as: UTF8.self)
    }
}
