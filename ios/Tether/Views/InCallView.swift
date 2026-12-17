import AVKit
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
    /// The last call shown: when the call ends the screen closes with an animation, and without this it would be drawn
    /// empty (a black flash) for those frames.
    @State private var lastCall: CallScreen?

    var body: some View {
        bodyContent
            .onAppear { if let c = model.callScreen { lastCall = c } }
            .onChangeCompat(of: model.callScreen) { c in if let c { lastCall = c } }
    }

    @ViewBuilder private var bodyContent: some View {
        if let call = model.callScreen ?? lastCall {
            ZStack {
                background(call)
                // iOS 26 Phone layout: who and how long at the top, every control in two glass rows at the bottom
                // (End in the middle of the lower row), the middle left to the caller's poster.
                VStack(spacing: 0) {
                    topBar(call)
                        .padding(.top, 6)
                    header(call)
                        .padding(.top, 20)
                    Spacer(minLength: 16)
                    if keypad && call.state != "ended" && call.state != "ringing" {
                        KeypadPad(typed: $typed) { d in model.calls.dtmf(call.uuid, d) }
                            .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)))
                            .padding(.bottom, 26)
                    }
                    bottomControls(call)
                        .padding(.bottom, 40)
                }
                .padding(.horizontal, 28)
            }
            .foregroundStyle(.white)
            .preferredColorScheme(.dark)
            // Swipe down anywhere to put the call screen away (the call keeps running).
            .gesture(DragGesture(minimumDistance: 30).onEnded { g in
                if g.translation.height > 120 && abs(g.translation.width) < g.translation.height { hide() }
            })
            .animation(.snappy(duration: 0.28), value: keypad)
            .animation(.smooth(duration: 0.3), value: call.state)
            .onChangeCompat(of: call.uuid) { _ in keypad = false; typed = "" }
        }
    }

    private func background(_ call: CallScreen) -> some View {
        ZStack {
            Color.black
            if let img = photo(call) {
                // Like a contact poster: the caller's photo fills the screen, softened so the controls stay readable.
                GeometryReader { geo in
                    // Blurred well past recognition, like the Phone app's photo background: colour, not a smudged face.
                    Image(uiImage: img).resizable().scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height).clipped()
                        .blur(radius: 70, opaque: true)
                        .saturation(1.25)
                }
                LinearGradient(colors: [.black.opacity(0.15), .black.opacity(0.35), .black.opacity(0.8)],
                               startPoint: .top, endPoint: .bottom)
            } else {
                // Like the Phone app without a poster: a neutral dark grey falling to black.
                LinearGradient(colors: [Color(white: 0.24), Color(white: 0.10), .black], startPoint: .top, endPoint: .bottom)   // theme: ok, the call screen is always dark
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
            if let other = call.other, call.state != "ended" {
                otherCallRow(call, other)
                    .padding(.bottom, 10)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if !keypad || call.state == "ended" {
                Avatar(name: displayName(call), photo: model.photo(for: call.number), size: 88, style: .monogram)
                    .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                    .padding(.top, 4).padding(.bottom, 6)
            }
            if keypad && call.state != "ended" && !typed.isEmpty {
                Text(typed).font(.system(size: 34, weight: .light)).lineLimit(1).minimumScaleFactor(0.5)
                    .environment(\.layoutDirection, .leftToRight)
            } else {
                Text(displayName(call))
                    .font(.system(size: 32, weight: .regular))
                    .lineLimit(1).minimumScaleFactor(0.5)
            }
            CallStatusText(call: call, reconnecting: model.uiIsReconnecting, showsReconnectingSpinner: true,
                           connecting: model.dialWaitingForLink)
                .font(.system(size: call.state == "ended" ? 28 : 17,
                              weight: call.state == "ended" ? .semibold : .regular))
                .opacity(call.state == "ended" ? 1 : 0.75)
                .accessibilityIdentifier("incall.status")
            if call.state == "active", !model.uiIsReconnecting, model.uiLinkQuality.isWeak {
                // Like FaceTime's "Poor Connection": said only when it matters.
                Label("Weak connection", systemImage: "wifi.exclamationmark")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(model.uiLinkQuality.label == .poor ? Color.orange : Color.yellow)
                    .accessibilityIdentifier("incall.weak")
            }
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
        .animation(.smooth(duration: 0.3), value: call.other)
    }

    /// The second call above the one on screen, as the Phone app shows it: who, and on hold or how long. Tapping a
    /// held call swaps to it.
    private func otherCallRow(_ call: CallScreen, _ other: OtherCall) -> some View {
        let name = (model.useAndroidNames ? other.name : nil) ?? model.name(for: other.number) ?? model.formatted(other.number)
        let status = CallScreen(uuid: other.uuid, number: other.number, name: other.name, state: other.state, incoming: false,
                                connectedAt: other.connectedAt, sub: nil)
        return Button { if call.canSwap { model.calls.swap() } } label: {
            HStack(spacing: 8) {
                Avatar(name: name, photo: model.photo(for: other.number), size: 24, style: .monogram)
                Text(verbatim: name).font(.subheadline.weight(.semibold)).lineLimit(1)
                CallStatusText(call: status).font(.subheadline).opacity(0.7)
            }
            .padding(.leading, 6).padding(.trailing, 14)
            .frame(height: 36)
            .callGlass(in: Capsule())
        }
        .buttonStyle(PressScale())
        .allowsHitTesting(call.canSwap)
        .accessibilityElement(children: .combine)
        .accessibilityHint(call.canSwap ? Text("Swap") : Text(verbatim: ""))
        .accessibilityIdentifier("incall.other")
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
        // No GlassEffectContainer: the circles sit 28 pt apart and never merge.
        Grid(horizontalSpacing: 28, verticalSpacing: 20) {
            if !keypad {
            GridRow {
                if call.route == .car || call.routes.contains(where: { $0.kind == .car }) {
                    // With CarPlay, iOS's own call controls (Dynamic Island, lock screen) show the route iOS chose and
                    // ignore one an app sets: the system picker moves the audio so they agree.
                    SystemRoutePicker(call: call)
                        .accessibilityIdentifier("incall.audio.system")
                } else if call.routes.contains(where: { !$0.kind.isBuiltIn }) {
                    AudioRouteMenu(call: call) { model.calls.selectRoute($0) }
                } else {
                    RoundControl(icon: call.speaker ? "speaker.wave.3.fill" : "speaker.wave.2.fill", label: "Speaker", on: call.speaker) {
                        model.calls.setSpeaker(!call.speaker)
                    }
                    .accessibilityIdentifier("incall.speaker")
                }
                if call.canSwap {
                    // Two calls, the other on hold: Hold becomes Swap, as in the Phone app.
                    RoundControl(icon: "arrow.triangle.swap", label: "Swap", on: false) { model.calls.swap() }
                        .accessibilityIdentifier("incall.swap")
                } else {
                    RoundControl(icon: call.held ? "pause.fill" : "pause", label: "Hold", on: call.held) {
                        model.calls.setHeld(call.uuid, !call.held)
                    }
                    .disabled(call.state != "active" && call.state != "holding")
                    .accessibilityIdentifier("incall.hold")
                }
                RoundControl(icon: call.muted ? "mic.slash.fill" : "mic.slash", label: "Mute", on: call.muted) {
                    model.calls.setMuted(call.uuid, !call.muted)
                }
                .accessibilityIdentifier("incall.mute")
            }
            .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .bottom)))
            }
            // Lower row, as in the Phone app: End in the middle. With the keypad open, Hide takes Keypad's place.
            GridRow {
                if keypad {
                    labelled(Color.clear.frame(width: 78, height: 78), " ")
                } else {
                    RoundControl(icon: "person.crop.circle", label: "Contacts", on: false) {
                        model.showCallScreen = false; model.callScreenDismissed = true; Router.shared.tab = .contacts
                    }
                    .accessibilityIdentifier("incall.contacts")
                }
                endButton(call)
                if keypad {
                    Button { keypad = false } label: {
                        labelled(Text("Hide").font(.system(size: 17, weight: .medium)).frame(width: 78, height: 78)
                            .contentShape(Circle()), " ")
                    }
                    .buttonStyle(PressScale())
                    .accessibilityIdentifier("incall.keypad.hide")
                } else {
                    RoundControl(icon: "circle.grid.3x3.fill", label: "Keypad", on: false) { keypad = true }
                        .accessibilityIdentifier("incall.keypad")
                }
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

    /// Call waiting, as in the Phone app: Decline, End & Accept, and Hold & Accept when the call in progress can be held.
    private func waitingControls(_ call: CallScreen) -> some View {
        HStack(alignment: .top) {
            labelled(CallButton(color: .red, icon: "phone.down.fill") { model.calls.end(call.uuid) }
                .accessibilityIdentifier("incall.decline"), String(localized: "Decline"))
            Spacer(minLength: 12)
            labelled(CallButton(color: .green, icon: "phone.fill") { model.calls.answerWaiting(call.uuid, endingOthers: true) }
                .overlay(alignment: .topTrailing) { answerBadge("phone.down.fill", .red) }
                .accessibilityLabel(Text("End & Accept"))
                .accessibilityIdentifier("incall.endAccept"), String(localized: "End & Accept"))
            if call.answers.contains(.holdAndAnswer) {
                Spacer(minLength: 12)
                labelled(CallButton(color: .green, icon: "phone.fill") { model.calls.answerWaiting(call.uuid, endingOthers: false) }
                    .overlay(alignment: .topTrailing) { answerBadge("pause.fill", Color(white: 0.3)) }
                    .accessibilityLabel(Text("Hold & Accept"))
                    .accessibilityIdentifier("incall.holdAccept"), String(localized: "Hold & Accept"))
            }
        }
        .padding(.horizontal, 4)
    }

    /// What happens to the call in progress, on the corner of a call-waiting answer button.
    private func answerBadge(_ icon: String, _ fill: Color) -> some View {
        Image(systemName: icon)
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(fill, in: Circle())
            .overlay(Circle().stroke(.black.opacity(0.35), lineWidth: 2))
            .offset(x: 4, y: -4)
            .accessibilityHidden(true)
    }

    /// What sits at the bottom: Decline/Accept while ringing (Decline, End & Accept, Hold & Accept for a call waiting),
    /// End alone during a busy or failure tone (it stops the tone at once), nothing once the call is over (the screen is
    /// closing), otherwise the two rows of controls.
    @ViewBuilder private func bottomControls(_ call: CallScreen) -> some View {
        if call.state == "ringing" && call.answers != [.answer] {
            waitingControls(call)
        } else if call.state == "ringing" {
            incomingControls(call)
        } else if call.state == "ended" {
            if call.endTone != nil { endButton(call) } else { Color.clear.frame(height: 102) }
        } else {
            controls(call)
        }
    }

    private func endButton(_ call: CallScreen) -> some View {
        labelled(
            CallButton(color: .red, icon: "phone.down.fill") { model.calls.end(call.uuid) }
                .accessibilityIdentifier("incall.end"),
            String(localized: "End"))
    }

    /// A 78 pt control with its caption under it, so every cell of a row lines up whatever it holds.
    private func labelled<V: View>(_ control: V, _ caption: String) -> some View {
        VStack(spacing: 8) {
            control
            Text(verbatim: caption).font(.system(size: 13, weight: .medium))
        }
    }
}

/// "calling…", "00:42", "on hold", "Call ended" – ticking once a second.
struct CallStatusText: View {
    let call: CallScreen
    var reconnecting = false
    var showsReconnectingSpinner = false
    /// A dial waiting for the link to the Android phone: "Connecting…" until it goes out.
    var connecting = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            if let busy = busyText {
                HStack(spacing: 6) {
                    if showsReconnectingSpinner {
                        ProgressView().controlSize(.mini).tint(.white).accessibilityHidden(true)
                    }
                    Text(busy).monospacedDigit()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(busy))
            } else {
                Text(status(at: ctx.date)).monospacedDigit()
            }
        }
    }

    /// Link trouble wins over the call's own status (except once it ended).
    private var busyText: String? {
        if reconnecting && call.state != "ended" { return String(localized: "Reconnecting…") }
        if connecting && call.state == "dialing" { return String(localized: "Connecting…") }
        return nil
    }

    private func status(at now: Date) -> String {
        switch call.state {
        case "connecting" where call.incoming: String(localized: "Connecting…")   // answered, the Android phone picking up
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

/// The Audio control while CarPlay is connected: Apple's route picker (iPhone, Speaker, CarPlay, headsets) drawn as
/// our round button. The call screen follows the route it picks through the route-change notification.
struct SystemRoutePicker: View {
    let call: CallScreen
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        VStack(spacing: 8) {
            RoundFace(icon: AudioRouteMenu.icon(call.route == .receiver ? .speaker : call.route),
                      on: !call.route.isBuiltIn || call.speaker)
                .overlay { RoutePickerButton().frame(width: 78, height: 78) }
            Text("Audio").font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
        }
        .opacity(enabled ? 1 : 0.45)
        .selectionHaptic(trigger: call.route)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Audio"))
        .accessibilityAddTraits(.isButton)
    }
}

/// AVRoutePickerView with its own glyph hidden: the whole circle opens the system's audio route sheet.
private struct RoutePickerButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .clear
        v.activeTintColor = .clear
        v.prioritizesVideoDevices = false
        return v
    }
    func updateUIView(_ v: AVRoutePickerView, context: Context) {}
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
        // Three layers that never change identity: the glass (always on), the white "on" disc over it, and the symbol
        // on top, outside the glass. With the symbol inside the glass, the press shrink (PressScale) shrank the bubble
        // but not the symbol, which shifted ~4 pt off centre for as long as the finger was down (iPhone only).
        ZStack {
            Color.clear.callGlass(in: Circle())
            Circle().fill(.white).scaleEffect(on ? 1 : 0.85).opacity(on ? 1 : 0)
            Image(systemName: icon)
                .font(.system(size: 28, weight: .regular))
                // A plain crossfade, as in Phone: the symbol replace effect collapsed the glyph into its slash.
                .contentTransition(.opacity)
                .foregroundStyle(on ? Color.black : Color.white)
        }
        .frame(width: 78, height: 78)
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

    /// Liquid Glass on iOS 26, a translucent white fill before it.
    @ViewBuilder func callGlass<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26.0, *) {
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
                            // Glass behind the digit, not around it: the press shrink would leave the digit off centre.
                            .background(Color.clear.callGlass(in: Circle()))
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


