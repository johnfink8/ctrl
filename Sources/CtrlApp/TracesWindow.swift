import CtrlCore
import SwiftUI

/// Clean native macOS Traces inspector window showing recent turns, TTFT, cache hits, and tool payloads.
struct TracesInspectorView: View {
    let controller: AppController
    @State private var selectedTraceID: String?

    var body: some View {
        NavigationSplitView {
            List(controller.traces, id: \.id, selection: $selectedTraceID) { trace in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(trace.userText)
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(1)
                        Spacer()
                        Text(trace.status)
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(statusColor(trace.status).opacity(0.18), in: Capsule())
                    }
                    HStack(spacing: 8) {
                        if let ttft = trace.ttftMs {
                            Text(String(format: "TTFT %.0fms", ttft))
                        }
                        Text(String(format: "Total %.0fms", trace.totalMs))
                        if trace.promptTokens > 0 {
                            let pct = Double(trace.cachedTokens) / Double(trace.promptTokens) * 100
                            Text(String(format: "Cache %.0f%%", pct))
                        }
                        Text("Tools \(trace.toolCallsCount)")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
            .navigationTitle("Traces")
            .toolbar {
                Button {
                    controller.edit(.reloadTraces)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Reload traces")
            }
        } detail: {
            if let id = selectedTraceID, let trace = controller.traces.first(where: { $0.id == id }) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(trace.userText).font(.headline)
                        LabeledContent("Trace ID", value: trace.id)
                        LabeledContent("Thread ID", value: trace.threadID)
                        LabeledContent("Frontmost App", value: trace.frontApp ?? "—")
                        LabeledContent("Status", value: trace.status)
                        LabeledContent("Tokens", value: "prompt=\(trace.promptTokens) cached=\(trace.cachedTokens) completion=\(trace.completionTokens)")
                        if let err = trace.error {
                            LabeledContent("Error", value: err)
                                .foregroundStyle(.red)
                        }
                        if let detail = trace.detailJSON, !detail.isEmpty {
                            Text("Tool Invocations").font(.subheadline.bold()).padding(.top, 6)
                            Text(detail)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("Select a trace to inspect latency, KV cache hits, and tool calls.")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minWidth: 680, minHeight: 420)
        .onAppear {
            controller.edit(.reloadTraces)
            if selectedTraceID == nil { selectedTraceID = controller.traces.first?.id }
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "completed", "tier0": return .green
        case "awaiting_confirmation": return .orange
        case "cancelled": return .secondary
        default: return .red
        }
    }
}
