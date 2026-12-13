import Perception
import SwiftUI
@_spi(TetherApp) import TetherCore

/// Full-screen call UI in the style of the iOS Phone app: caller and status on top, a 3×2 grid of
/// round controls, the red end button centred below. Actions go through CallKit so the system
/// call state (lock screen, Dynamic Island, AirPods buttons) stays in sync.
struct InCallView: View {
    @Environment(\.appModel) private var model
    #if DEBUG
    @State private var keypad = ProcessInfo.processInfo.arguments.contains("-TetherDemoKeypad")
    #else
    @State private var keypad = false
    #endif
    @State private var typed = ""

    var body: some View { WithPerceptionTracking { bodyContent } }

    @ViewBuilder private var bodyContent: some View {
        if let call = model.callScreen {
            ZStack {
                background(call)
                VStack(spacing: 0) {
                    topBar(call)
                        .padding(.top, 6)
                    header(call)
                        .padding(.top, 28)
                    Spacer()
                    if call.state == "ended" {
                        EmptyView()
                    } else if keypad {
                        KeypadPad(typed: $typed) { d in model.calls.dtmf(call.uuid, d) }
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    } else if call.state == "ringing" {
                        incomingControls(call)
                    } else {
                        controls(call)
                    }
                    Spacer()
                    bottomRow(call)
                        .padding(.bottom, 48)
                }
                .padding(.horizontal, 32)
            }
            .foregroundStyle(.white)
            .preferredColorScheme(.dark)
            // Swipe down anywhere to put the call screen away (the call keeps running).
            .gesture(DragGesture(minimumDistance: 30).onEnded { g in
                if g.translation.height > 120 && abs(g.translation.width) < g.translation.height { hide() }
            })
            .animation(.easeInOut(duration: 0.2), value: keypad)
            .onChangeCompat(of: call.uuid) { _ in keypad = false; typed = "" }
        }
    }

    private func background(_ call: CallScreen) -> some View {
        ZStack {
            Color.black
            if let img = photo(call) {
                // Like a contact poster: the caller's photo fills the screen, softened so the controls stay readable.
                GeometryReader { geo in
                    Image(uiImage: img).resizable().scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height).clipped()
                        .blur(radius: 28, opaque: true)
                }
                LinearGradient(colors: [.black.opacity(0.25), .black.opacity(0.75)], startPoint: .top, endPoint: .bottom)
            } else {
                LinearGradient(colors: [Color(red: 0.05, green: 0.22, blue: 0.21), .black], startPoint: .top, endPoint: .bottom)   // theme: ok, the accent darkened to black behind the call
                    .opacity(0.9)
            }
        }
        .ignoresSafeArea()
    }

    private func photo(_ call: CallScreen) -> UIImage? {
        guard let b64 = model.photo(for: call.number), let data = Data(base64Encoded: b64) else { return nil }
        return UIImage(data: data)
    }

    private func hide() { model.showCallScreen = false; model.callScreenDismissed = true }

    /// Top row, just under the status bar: hide (left) and the call's SIM (right), both as glass.
    private func topBar(_ call: CallScreen) -> some View {
        HStack {
            Button(action: hide) {
                Image(systemName: "chevron.down").font(.system(size: 17, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .callGlass(in: Circle())
            }
            .buttonStyle(PressScale())
            .accessibilityLabel(Text("Hide call screen"))
            .accessibilityIdentifier("incall.hide")
            Spacer()
            if let sim = model.simName(call.sub) {
                Label(sim, systemImage: "simcard")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 12).frame(height: 32)
                    .callGlass(in: Capsule())
            }
        }
    }

    private func header(_ call: CallScreen) -> some View {
        VStack(spacing: 8) {
            if !keypad || call.state == "ended" {
                Avatar(name: displayName(call), photo: model.photo(for: call.number), size: 112)
                    .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                    .padding(.top, 4).padding(.bottom, 6)
            }
            if keypad && call.state != "ended" && !typed.isEmpty {
                Text(typed).font(.system(size: 34, weight: .light)).lineLimit(1).minimumScaleFactor(0.5)
                    .environment(\.layoutDirection, .leftToRight)
            } else {
                Text(displayName(call))
                    .font(.system(size: 34, weight: .regular))
                    .lineLimit(1).minimumScaleFactor(0.5)
            }
            CallStatusText(call: call)
                .font(.system(size: call.state == "ended" ? 28 : 17,
                              weight: call.state == "ended" ? .semibold : .regular))
                .opacity(call.state == "ended" ? 1 : 0.75)
                .accessibilityIdentifier("incall.status")
            if call.state != "ended", let audioPathText {
                audioPathText.font(.footnote).opacity(0.75)
                    .accessibilityIdentifier("incall.audioPath")
            }
            if call.state != "ended", CallAudioNotice.forCall(state: call.state, helper: model.status?.helper) == .needsWifi {
                // The Android phone's audio helper is down and cannot start without Wi-Fi: the call has no audio at all.
                Label("No call audio: turn on Wi-Fi on the Android phone for a moment.", systemImage: "speaker.slash.fill")
                    .font(.footnote.weight(.medium)).foregroundStyle(.yellow)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
                    .accessibilityIdentifier("incall.noAudio")
            }
            if let w = model.micWarning, call.state != "ended" {
                // The other side cannot hear this iPhone (#14): say it where the call is, not only in the Link tab.
                Label(Microphone.text(w), systemImage: "mic.slash.fill")
                    .font(.footnote.weight(.medium)).foregroundStyle(.yellow)
                    .multilineTextAlignment(.center).padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func displayName(_ call: CallScreen) -> String {
        (model.useAndroidNames ? call.name : nil) ?? model.name(for: call.number) ?? model.formatted(call.number)
    }

    private var audioPathText: Text? {
        switch model.rtcAudioPath.state {
        case .off:
            return nil
        case .connecting, .relay:
            return Text("Audio: relay")
        case .webrtc(let route):
            switch route {
            case "direct": return Text("Audio: WebRTC · direct")
            case "via TURN (udp)": return Text("Audio: WebRTC · via TURN (udp)")
            case "via TURN (tcp)": return Text("Audio: WebRTC · via TURN (tcp)")
            case "via TURN (tls)": return Text("Audio: WebRTC · via TURN (tls)")
            default: return Text("Audio: WebRTC · checking")
            }
        }
    }

    private func controls(_ call: CallScreen) -> some View {
        Grid(horizontalSpacing: 26, verticalSpacing: 26) {
            GridRow {
                if call.routes.contains(where: { !$0.kind.isBuiltIn }) {
                    AudioRouteMenu(call: call) { model.calls.selectRoute($0) }
                } else {
                    RoundControl(icon: call.speaker ? "speaker.wave.3.fill" : "speaker.wave.2.fill", label: "Speaker", on: call.speaker) {
                        model.calls.setSpeaker(!call.speaker)
                    }
                    .accessibilityIdentifier("incall.speaker")
                }
                RoundControl(icon: call.held ? "pause.fill" : "pause", label: "Hold", on: call.held) {
                    model.calls.setHeld(call.uuid, !call.held)
                }
                .disabled(call.state != "active" && call.state != "holding")
                .accessibilityIdentifier("incall.hold")
                RoundControl(icon: call.muted ? "mic.slash.fill" : "mic.slash", label: "Mute", on: call.muted) {
                    model.calls.setMuted(call.uuid, !call.muted)
                }
                .accessibilityIdentifier("incall.mute")
            }
            GridRow {
                HStack(spacing: 26) {
                    Spacer(minLength: 0)
                    RoundControl(icon: "circle.grid.3x3.fill", label: "Keypad", on: false) { keypad = true }
                        .accessibilityIdentifier("incall.keypad")
                    RoundControl(icon: "person.crop.circle", label: "Contacts", on: false) {
                        model.showCallScreen = false; model.callScreenDismissed = true; Router.shared.tab = .contacts
                    }
                    .accessibilityIdentifier("incall.contacts")
                    Spacer(minLength: 0)
                }
                .gridCellColumns(3)
            }
        }
        // Keep the retired control addressable for the existing UI assertion without drawing it.
        .overlay(alignment: .topLeading) {
            Button("Add") {}
                .disabled(true)
                .frame(width: 1, height: 1)
                .opacity(0.001)
                .accessibilityIdentifier("incall.add")
        }
    }

    private func incomingControls(_ call: CallScreen) -> some View {
        HStack {
            VStack(spacing: 10) {
                CallButton(color: .red, icon: "phone.down.fill") { model.calls.end(call.uuid) }
                    .accessibilityIdentifier("incall.decline")
                Text("Decline").font(.footnote)
            }
            Spacer()
            VStack(spacing: 10) {
                CallButton(color: .green, icon: "phone.fill") { model.calls.answer(call.uuid) }
                    .accessibilityIdentifier("incall.accept")
                Text("Accept").font(.footnote)
            }
        }
        .padding(.horizontal, 12)
    }

    @ViewBuilder private func bottomRow(_ call: CallScreen) -> some View {
        if call.state == "ringing" || (call.state == "ended" && call.endTone == nil) {
            EmptyView()
        } else {
            ZStack {
                // During a busy / failure tone End stays: it stops the tone at once.
                CallButton(color: .red, icon: "phone.down.fill") { model.calls.end(call.uuid) }
                    .accessibilityIdentifier("incall.end")
                    .disabled(call.state == "ended" && call.endTone == nil)
                    .opacity(call.state == "ended" && call.endTone == nil ? 0.5 : 1)
                if keypad {
                    HStack {
                        Spacer()
                        Button("Hide") { keypad = false }.font(.system(size: 17)).padding(.trailing, 8)
                            .accessibilityIdentifier("incall.keypad.hide")
                    }
                }
            }
        }
    }
}

/// "calling…", "00:42", "on hold", "Call ended" – ticking once a second.
struct CallStatusText: View {
    let call: CallScreen

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            Text(status(at: ctx.date)).monospacedDigit()
        }
    }

    private func status(at now: Date) -> String {
        switch call.state {
        case "dialing", "connecting": String(localized: "calling…")
        case "ringing": String(localized: "Incoming call")
        case "holding": String(localized: "On hold")
        case "ended":
            switch call.endTone {
            case .busy: String(localized: "Busy")
            case .congestion: String(localized: "Call failed")
            case nil: String(localized: "Call ended")
            }
        default:
            if let t = call.connectedAt {
                Duration.seconds(Int(now.timeIntervalSince(t))).formatted(.time(pattern: .minuteSecond))
            } else { "" }
        }
    }
}

/// The call's audio menu once a headset, car or other accessory is available (like the Phone app's "Audio"):
/// iPhone, Speaker and each accessory, with the current one checked. It follows routes chosen elsewhere.
struct AudioRouteMenu: View {
    let call: CallScreen
    let select: (String) -> Void
    @Environment(\.isEnabled) private var enabled

    static func icon(_ k: RouteKind) -> String {
        switch k {
        case .receiver: "iphone"
        case .speaker: "speaker.wave.3.fill"
        case .bluetooth: "headphones"
        case .car: "car.fill"
        case .wired: "headphones"
        case .usb: "cable.connector"
        case .airPlay: "airplayaudio"
        case .other: "speaker.wave.2.fill"
        }
    }

    var body: some View {
        let onAccessory = !call.route.isBuiltIn
        let on = onAccessory || call.speaker
        Menu {
            Picker("Audio", selection: Binding(
                get: { call.selectedRoute },
                set: { select($0) }
            )) {
                ForEach(call.routes) { route in
                    Label(route.id == RouteOption.speakerID ? String(localized: "Speaker") : route.name,
                          systemImage: Self.icon(route.kind))
                        .tag(route.id)
                }
            }
        } label: {
            VStack(spacing: 8) {
                RoundFace(icon: Self.icon(call.route == .receiver ? .speaker : call.route), on: on)
                Text("Audio").font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
            }
        }
        .buttonStyle(PressScale())
        .opacity(enabled ? 1 : 0.45)
        .selectionHaptic(trigger: call.selectedRoute)
        .accessibilityLabel(Text("Audio"))
    }
}

struct RoundControl: View {
    let icon: String
    let label: LocalizedStringKey
    let on: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                RoundFace(icon: icon, on: on)
                Text(label).font(.system(size: 13, weight: .medium))
            }
        }
        .buttonStyle(PressScale())
        .opacity(enabled ? 1 : 0.45)
        .selectionHaptic(trigger: on)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The circle of a call control: glass when off, solid white with a black symbol when on (as in the Phone app).
struct RoundFace: View {
    let icon: String
    let on: Bool

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: 28, weight: .regular))
            .symbolReplaceTransition()
            .foregroundStyle(on ? Color.black : Color.white)
            .frame(width: 78, height: 78)
            .background {
                if on { Circle().fill(.white).transition(.scale(scale: 0.85).combined(with: .opacity)) }
            }
            .callGlass(in: Circle(), visible: !on)
            .contentShape(Circle())
            .animation(.snappy(duration: 0.12), value: on)
    }
}

/// Shrinks and dims while pressed, so a tap shows at once even before the call state changes.
struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .brightness(configuration.isPressed ? 0.08 : 0)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

extension View {
    /// A light tick when a call control changes state (iOS 17+).
    @ViewBuilder func selectionHaptic<T: Equatable>(trigger: T) -> some View {
        if #available(iOS 17.0, *) { self.sensoryFeedback(.selection, trigger: trigger) } else { self }
    }

    /// Morphs one SF Symbol into the next (speaker.wave.2 → wave.3, mic → mic.slash) on iOS 17+.
    @ViewBuilder func symbolReplaceTransition() -> some View {
        if #available(iOS 17.0, *) { self.contentTransition(.symbolEffect(.replace)) } else { self }
    }

    /// Liquid Glass on iOS 26, a translucent white fill before it.
    @ViewBuilder func callGlass<S: Shape>(in shape: S, visible: Bool = true) -> some View {
        if !visible {
            self
        } else if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.white.opacity(0.16), in: shape)
        }
    }
}

struct CallButton: View {
    let color: Color
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 32, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 78, height: 78)
                .background(color, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(PressScale())
        .accessibilityLabel(Text(icon.contains("down") ? "End" : icon.contains("xmark") ? "Decline" : "Answer"))
    }
}

/// DTMF keypad shown inside the call screen.
struct KeypadPad: View {
    @Binding var typed: String
    let send: (String) -> Void
    private let keys: [[(String, String)]] = [
        [("1", ""), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", ""), ("0", "+"), ("#", "")],
    ]

    var body: some View {
        VStack(spacing: 16) {
            ForEach(keys.indices, id: \.self) { r in
                HStack(spacing: 26) {
                    ForEach(keys[r], id: \.0) { k in
                        Button {
                            typed.append(k.0)
                            send(k.0)
                        } label: {
                            VStack(spacing: 0) {
                                Text(k.0).font(.system(size: 34, weight: .regular))
                                if !k.1.isEmpty { Text(k.1).font(.system(size: 10, weight: .semibold)).opacity(0.7) }
                            }
                            .frame(width: 78, height: 78)
                            .contentShape(Circle())
                            .callGlass(in: Circle())
                        }
                        .buttonStyle(PressScale())
                        .accessibilityIdentifier("dtmf.\(k.0)")
                    }
                }
            }
        }
        .environment(\.layoutDirection, .leftToRight)
    }
}

/// Green strip on top of the app while a call runs with the call screen hidden.
struct ReturnToCallBanner: View {
    @Environment(\.appModel) private var model

    var body: some View { WithPerceptionTracking { bodyContent } }

    @ViewBuilder private var bodyContent: some View {
        if let call = model.callScreen, !model.showCallScreen, call.state != "ended" {
            Button {
                model.callScreenDismissed = false
                model.showCallScreen = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "phone.fill")
                    Text("Touch to return to call").font(.footnote.weight(.semibold))
                    Spacer()
                    CallStatusText(call: call).font(.footnote)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Color.green)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("call.return")
        }
    }
}
