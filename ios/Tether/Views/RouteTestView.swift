import Perception
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct RouteTestView: View {
    @Environment(\.appModel) private var model
    @State private var didCopy = false

    var body: some View {
        WithPerceptionTracking {
            let runner = model.routeTest
            List {
                Section {
                    Text("Compares the relay WebSocket baseline with direct WebRTC and TURN-only routes.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if runner.isRunning {
                        ProgressView(value: runner.overallProgress)
                        Text(runner.currentPhaseTitle.map { LocalizedStringKey($0) } ?? LocalizedStringKey("Running"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        guard let config = model.identity.relay else { return }
                        runner.start(config: config)
                    } label: {
                        if runner.isRunning { ProgressView() }
                        else { Text("Start route test") }
                    }
                    .disabled(runner.isRunning || !model.relaySocketConnected)
                }

                if !runner.dateTime.isEmpty {
                    Section {
                        LabeledContent("Date and time", value: runner.dateTime)
                        LabeledContent("Network", value: runner.networkType)
                        LabeledContent("App version", value: runner.appVersion)
                    }
                }

                if runner.results.isEmpty {
                    Section("Results") {
                        Text("No results yet.")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Section("Results") {
                        ForEach(runner.results) { result in
                            RouteTestPhaseRow(result: result)
                        }
                    }
                    Section {
                        Button(didCopy ? "Copied" : "Copy results", action: copyResults)
                    }
                }
            }
            .navigationTitle("Route test (experiment)")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func copyResults() {
        let runner = model.routeTest
        var lines = [
            "Tether route test",
            "Date and time: \(runner.dateTime)",
            "iPhone network: \(runner.networkType)",
            "App version: \(runner.appVersion)",
            "",
        ]
        for result in runner.results {
            if let failure = result.failure {
                lines.append("\(result.phase): failed: \(failure)")
                continue
            }
            lines.append("\(result.phase): route=\(result.route); sent=\(result.sent); received=\(result.received); loss=\(String(format: "%.1f%%", result.lossPercent)); RTT median/p95/max=\(format(result.rttMedianMs))/\(format(result.rttP95Ms))/\(format(result.rttMaxMs)) ms; longest gap=\(String(format: "%.1f", result.longestGapMs)) ms; stalls=\(result.stalls); connect=\(format(result.connectMs)) ms")
        }
        UIPasteboard.general.setItems(
            [[UTType.plainText.identifier: lines.joined(separator: "\n")]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)]
        )
        didCopy = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { didCopy = false }
    }

    private func format(_ value: Double?) -> String {
        value.map { String(format: "%.1f", $0) } ?? "n/a"
    }
}

private struct RouteTestPhaseRow: View {
    let result: RouteTestPhaseResult

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(LocalizedStringKey(result.phase))
                .font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                row("Route", result.route)
                if let failure = result.failure {
                    row("Failure", failure)
                } else {
                    row("Sent", "\(result.sent)")
                    row("Received", "\(result.received)")
                    row("Loss", String(format: "%.1f%%", result.lossPercent))
                    row("RTT median", metric(result.rttMedianMs))
                    row("RTT p95", metric(result.rttP95Ms))
                    row("RTT max", metric(result.rttMaxMs))
                    row("Longest gap", String(format: "%.1f ms", result.longestGapMs))
                    row("Stalls", "\(result.stalls)")
                    row("Connect time", result.connectMs.map { String(format: "%.1f ms", $0) } ?? "n/a")
                }
            }
            .font(.footnote)
        }
        .padding(.vertical, 4)
    }

    private func row(_ label: LocalizedStringKey, _ value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    private func metric(_ value: Double?) -> String {
        value.map { String(format: "%.1f ms", $0) } ?? "n/a"
    }
}
