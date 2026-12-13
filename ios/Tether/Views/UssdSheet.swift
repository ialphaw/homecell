import SwiftUI
import TetherCore

/// One line of a carrier-code conversation: what this iPhone sent, or the carrier's answer (or why there is none).
struct UssdLine: Identifiable, Equatable {
    let id = UUID()
    let fromMe: Bool
    let text: String
    var failed = false

    /// Persian / Arabic text lays out right to left, whatever the app language.
    var rightToLeft: Bool { text.unicodeScalars.contains { (0x0600...0x06FF).contains($0.value) || (0xFB50...0xFEFF).contains($0.value) } }

    /// A reply the Android phone accepts into the carrier's menu (protocol §5 `ussd.reply`): digits, *, #, +; 1–40.
    static func isReply(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 40 && s.allSatisfy { $0.isASCII && ($0.isNumber || $0 == "*" || $0 == "#" || $0 == "+") }
    }
}

/// The carrier-code (USSD) conversation, as the phone's own dialog shows it: the code, the carrier's answer and, while the
/// carrier's menu stays open, a field for the choice. Opened from the Keypad (a code like *100#) and Link › Phone tools.
struct UssdSheet: View {
    @Environment(\.appModel) private var model
    @State private var reply = ""
    @FocusState private var focused: Bool

    var body: some View { bodyContent }

    private var bodyContent: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(model.ussdLines) { line in
                            HStack {
                                if line.fromMe { Spacer(minLength: 60) }
                                // As the text bubbles: green with white text for what this iPhone sent, grey for the carrier;
                                // a Persian menu lays out right to left.
                                Text(line.text)
                                    .font(line.fromMe ? .body.monospaced() : .body)
                                    .foregroundStyle(line.failed ? Color.red : line.fromMe ? Color.white : Color.primary)
                                    .multilineTextAlignment(.leading)
                                    .textSelection(.enabled)
                                    .padding(.horizontal, 13).padding(.vertical, 8)
                                    .background(line.fromMe ? Color.green : Color(.systemGray5),
                                                in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                                    .environment(\.layoutDirection, line.rightToLeft ? .rightToLeft : .leftToRight)
                                    .accessibilityIdentifier(line.fromMe ? "ussd.sent" : "ussd.answer")
                                if !line.fromMe { Spacer(minLength: 40) }
                            }
                            .id(line.id)
                        }
                        if model.ussdPending {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Waiting for the carrier…").foregroundStyle(.secondary)
                            }
                            .accessibilityIdentifier("ussd.waiting")
                        }
                    }
                    .padding()
                }
                .onChangeCompat(of: model.ussdLines.count) { _ in
                    if let last = model.ussdLines.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                    if model.ussdSessionOpen { focused = true }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if model.ussdSessionOpen {
                    HStack(spacing: 8) {
                        TextField("Your choice", text: $reply)
                            .keyboardType(.phonePad)
                            .font(.body.monospaced())
                            .focused($focused)
                            .padding(.horizontal, 12).padding(.vertical, 9)
                            .background(Color(.secondarySystemBackground), in: Capsule())
                            .environment(\.layoutDirection, .leftToRight)
                            .accessibilityIdentifier("ussd.reply")
                        Button {
                            model.replyUssd(reply); reply = ""
                        } label: {
                            Image(systemName: "arrow.up.circle.fill").font(.system(size: 32))
                                .accessibilityLabel(Text("Send"))
                        }
                        .disabled(!UssdLine.isReply(reply.trimmingCharacters(in: .whitespaces)) || model.ussdPending || !model.linkState.isConnected)
                        .accessibilityIdentifier("ussd.send")
                    }
                    .padding(.horizontal).padding(.vertical, 8)
                    .background(.bar)
                }
            }
            .navigationTitle("Carrier code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if model.ussdSessionOpen {
                        Button("Cancel") { model.cancelUssd() }.accessibilityIdentifier("ussd.cancel")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { model.closeUssd() }.accessibilityIdentifier("ussd.done")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
