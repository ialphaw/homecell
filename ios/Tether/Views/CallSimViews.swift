import SwiftUI
import TetherCore

/// Link › Calls › SIM for calls (#81): only with two SIMs in the Android phone. Stored on this iPhone.
struct CallSimSection: View {
    @Environment(\.appModel) private var model
    @AppStorage(CallSimSetting.key) private var stored = CallSimSetting.phoneDefault.stored
    let sims: [SimInfo]

    var body: some View { bodyContent }

    @ViewBuilder private var bodyContent: some View {
        if sims.count > 1 {
            Section {
                // A SIM no longer in the Android phone shows (and dials) as the phone's default; it stays stored.
                Picker(selection: Binding(get: { CallSimSetting(stored: stored).effective(sims: sims.map(\.sub)).stored },
                                          set: { stored = $0 })) {
                    Text("Phone's default").tag(CallSimSetting.phoneDefault.stored)
                    ForEach(sims) { sim in Text(model.simLabel(sim)).tag(CallSimSetting.sim(sim.sub).stored) }
                    Text("Ask every time").tag(CallSimSetting.ask.stored)
                } label: {
                    Label("SIM for calls", systemImage: "simcard.2")
                }
                .accessibilityIdentifier("link.callSim")
                .id("callsim")   // -TetherDemoCallSim scrolls here (screenshots)
            } header: {
                Text("Calls")
            } footer: {
                LinkInformationFooter(
                    summary: String(localized: "Choose which SIM places calls."),
                    title: String(localized: "Calls"),
                    explanations: [String(localized: "Calls from Contacts, Favourites, Messages, links and Shortcuts go out on this SIM. The Keypad starts on it, and Recents calls back on the SIM the call used. Phone's default: the SIM chosen in your conversation with that number, else the Android phone's default for calls.")]
                )
            }
        }
    }
}

/// A call tapped while another is going on (RootView): end the current call and place this one, or keep the current call.
/// An alert, centred and modal: a dialog popover had no anchor here and let taps through to other rows.
struct BusyDialQuestion: ViewModifier {
    @Environment(\.appModel) private var model
    @Environment(\.router) private var router

    func body(content: Content) -> some View {
        let req = router.busyDial
        content.alert(
            req.map { String(localized: "End your call and call \(model.name(for: $0.number) ?? model.formatted($0.number))?") } ?? "",
            isPresented: Binding(get: { req != nil }, set: { if !$0 { router.busyDial = nil } }),
            presenting: req
        ) { r in
            Button("End & Call", role: .destructive) { model.endAllAndDial(r.number, sub: r.sub) }
                .accessibilityIdentifier("busyDial.endAndCall")
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("You're already on a call.")
        }
    }
}

/// "Ask every time": which SIM, before the call starts (RootView). Lists the SIMs by name.
struct CallSimQuestion: ViewModifier {
    @Environment(\.appModel) private var model
    @Environment(\.router) private var router

    func body(content: Content) -> some View {
        let req = router.simRequest
        content.confirmationDialog(
            req.map { String(localized: "Call \(model.name(for: $0.number) ?? model.formatted($0.number))") } ?? "",
            isPresented: Binding(get: { req != nil }, set: { if !$0 { router.simRequest = nil } }),
            titleVisibility: .visible, presenting: req
        ) { r in
            ForEach(model.sims) { sim in
                Button(model.simLabel(sim)) { model.dial(r.number, sub: sim.sub) }
                    .accessibilityIdentifier("callSim.\(sim.slot)")
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Choose the SIM for this call.")
        }
    }
}
