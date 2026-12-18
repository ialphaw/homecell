import Intents
import UserNotifications
import Observation
import SwiftUI
@_spi(TetherApp) import TetherCore
import UIKit
import MetricKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// The app is being terminated while it still ran (swiped away from the foreground or a running background):
    /// calls stop reaching this iPhone until it is opened again, so say so.
    func applicationWillTerminate(_ application: UIApplication) {
        MainActor.assumeIsolatedCompat {
            guard AppModel.shared.link.isPaired else { return }
            let c = UNMutableNotificationContent()
            c.title = String(localized: "Calls paused")
            c.body = String(localized: "The app was closed. Open it again to keep receiving calls and messages from your Android phone.")
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "app-closed", content: c,
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)))
        }
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Create the model (and with it the CBCentralManager) right away: when iOS relaunches us in the
        // background for a Bluetooth event, state restoration needs the manager during launch.
        ProblemMetricSubscriber.shared.register()
        Notifications.shared.setUp()
        MainActor.assumeIsolatedCompat {
            _ = AppModel.shared.calls // CXProvider must exist before a call can be reported
        }
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        MainActor.assumeIsolatedCompat {
            ProblemDiagnosticUploader.shared.uploadIfDue(model: AppModel.shared)
        }
    }
}

/// Receives MetricKit diagnostics, which are delivered after a later launch.
final class ProblemMetricSubscriber: NSObject, MXMetricManagerSubscriber {
    static let shared = ProblemMetricSubscriber()
    private var registered = false

    func register() {
        guard !registered else { return }
        registered = true
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXMetricPayload]) {}

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            for diagnostic in payload.crashDiagnostics ?? [] {
                let frames = Self.appFrames(in: diagnostic.callStackTree).prefix(3).joined(separator: ",")
                let termination = String((diagnostic.terminationReason ?? "-").prefix(40))
                let exceptionType = diagnostic.exceptionType.map { String(describing: $0) } ?? "-"
                let exceptionCode = diagnostic.exceptionCode.map { String(describing: $0) } ?? "-"
                let signal = diagnostic.signal.map { String(describing: $0) } ?? "-"
                let message = "ex=\(exceptionType)/\(exceptionCode) signal=\(signal) term=\(termination) frames=\(frames)"
                ProblemLog.shared.record(.error, code: "crash", message: message)
            }
            for diagnostic in payload.hangDiagnostics ?? [] {
                let milliseconds = diagnostic.hangDuration.converted(to: .milliseconds).value
                ProblemLog.shared.record(.warn, code: "hang", message: String(format: "hang %.0fms", milliseconds))
            }
        }
    }

    private static func appFrames(in tree: MXCallStackTree) -> [String] {
        let data = tree.jsonRepresentation()
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stacks = root["callStacks"] as? [[String: Any]] else { return [] }
        let executable = Bundle.main.executableURL?.lastPathComponent ?? ProcessInfo.processInfo.processName
        var frames: [String] = []
        func visit(_ frame: [String: Any]) {
            guard frames.count < 3 else { return }
            if let image = frame["binaryName"] as? String, image == executable,
               let offset = frame["offsetIntoBinaryTextSegment"] as? NSNumber {
                frames.append("\(image)+0x\(String(offset.uint64Value, radix: 16))")
            }
            for child in frame["subFrames"] as? [[String: Any]] ?? [] { visit(child) }
        }
        for stack in stacks {
            for frame in stack["callStackRootFrames"] as? [[String: Any]] ?? [] { visit(frame) }
        }
        return frames
    }
}

/// Simple navigation requests (e.g. tapping an SMS notification).
@MainActor @Observable
final class Router {
    static let shared = Router()
    var tab: Tab = .messages
    /// Messages is showing search results: the tab bar stays full size meanwhile. Scrolled results used to shrink it,
    /// and cancelling put back a list already at the top, so nothing scrolled up to bring it back.
    var messagesSearching = false
    var openThread: Int64?
    private(set) var expectedIncomingCid: String?
    @ObservationIgnored private var expectedIncomingAt: Date?
    @ObservationIgnored private var incomingCallExpiry: Task<Void, Never>?
    @ObservationIgnored private var recentlyEndedIncomingCids: [String] = []

    enum Tab: Hashable { case recents, contacts, keypad, messages, link }

    func open(thread: Int64) {
        tab = .messages
        openThread = thread
    }

    private static let incomingCallWindow: TimeInterval = 15

    private func clearIncomingCallExpectation() {
        incomingCallExpiry?.cancel()
        incomingCallExpiry = nil
        expectedIncomingCid = nil
        expectedIncomingAt = nil
    }

    private func finishIncomingCallExpectation() {
        clearIncomingCallExpectation()
        tab = .recents
    }

    /// The call is ringing here: the app opens as it is and leaves the call to iOS's own incoming-call banner (its
    /// full-screen page from the Dynamic Island). A call screen of ours presented while the app was still becoming
    /// active took no taps (2026-12-13), while iOS's buttons always do.
    private func incomingCallRings(_ cid: String) -> Bool {
        let model = AppModel.shared
        guard let screen = model.callScreen,
              model.calls.cid(for: screen.uuid) == cid,
              screen.state == "ringing", screen.incoming else { return false }
        return true
    }

    /// The matching call state arrived from Android after this notification was opened.
    func callUpdated(_ call: CallInfo) {
        if call.isEnded, call.isIncoming, !call.cid.isEmpty, call.cid.count <= 128 {
            recentlyEndedIncomingCids.removeAll { $0 == call.cid }
            recentlyEndedIncomingCids.append(call.cid)
            if recentlyEndedIncomingCids.count > 32 { recentlyEndedIncomingCids.removeFirst() }
        }

        guard let expectedCid = expectedIncomingCid, let expectedAt = expectedIncomingAt else { return }
        guard Date().timeIntervalSince(expectedAt) < Self.incomingCallWindow else {
            finishIncomingCallExpectation()
            return
        }
        guard call.cid == expectedCid else { return }
        if call.isEnded {
            finishIncomingCallExpectation()
            return
        }
        guard call.state == "ringing", call.isIncoming, !call.isElsewhere else { return }
        if incomingCallRings(expectedCid) { clearIncomingCallExpectation() }
    }

    private func expectIncomingCall(_ cid: String) {
        clearIncomingCallExpectation()
        guard !recentlyEndedIncomingCids.contains(cid) else {
            tab = .recents
            return
        }
        expectedIncomingCid = cid
        expectedIncomingAt = Date()

        let model = AppModel.shared
        if let screen = model.callScreen, model.calls.cid(for: screen.uuid) == cid {
            if screen.state == "ended" {
                finishIncomingCallExpectation()
            } else if screen.state == "ringing", screen.incoming, incomingCallRings(cid) {
                clearIncomingCallExpectation()
            }
        }
        guard expectedIncomingCid == cid else { return }

        incomingCallExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.incomingCallWindow))
            guard let self, !Task.isCancelled, self.expectedIncomingCid == cid else { return }
            self.finishIncomingCallExpectation()
        }
    }

    /// A number to call that came from outside the app, waiting for the owner's tap ("Call …?").
    var dialRequest: DialRequest?
    /// A number for the Keypad to show (the Keypad takes it and clears it).
    var keypadNumber: String?
    /// A call waiting for its SIM (Link › SIM for calls › Ask every time): the dialog of `CallSimQuestion`.
    var simRequest: DialRequest?

    struct DialRequest: Identifiable, Equatable {
        let id = UUID()
        let number: String
    }

    /// A call tapped while another is going on: the dialog of `BusyDialQuestion` (End & Call, or Cancel).
    var busyDial: BusyDial?

    struct BusyDial: Identifiable, Equatable {
        let id = UUID()
        let number: String
        let sub: Int?
    }

    /// A pairing link (`tether://pair?c=…`, the Android phone's QR code opened from the Camera app) waiting for
    /// the owner's tap ("Pair with …?").
    var pairRequest: PairRequest?

    struct PairRequest: Identifiable, Equatable {
        let id = UUID()
        let code: PairingCode
    }

    /// tel: / telprompt: (as the default calling app), tether:// call links and tether://pair links. Any web page
    /// can open these, so they never dial or pair by themselves: the owner confirms.
    func open(url: URL) {
        if url.scheme?.lowercased() == "tether", url.host?.lowercased() == "open" { return }
        if url.scheme?.lowercased() == "tether", url.host?.lowercased() == "messages" {
            tab = .messages
            return
        }
        if url.scheme?.lowercased() == "tether", url.host?.lowercased() == "call" {
            let cids = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "cid" } ?? []
            guard cids.count == 1, let cid = cids[0].value, !cid.isEmpty, cid.count <= 128 else { return }
            expectIncomingCall(cid)
            return
        }
        if PairingCode.isPairLink(url.absoluteString) {
            tab = .link
            // Never log the link: it holds the pairing token.
            if let code = PairingCode.parse(url.absoluteString) { pairRequest = PairRequest(code: code) }
            else { AppModel.shared.lastError = String(localized: "That pairing code is incomplete. Show a new code on the Android phone and scan it again.") }
            return
        }
        guard let n = DialLink.number(from: url) else { return }
        ask(n)
    }

    /// A tap in the Phone app's Recents, Siri or the Contacts app: an INStartCallIntent. The owner chose to call
    /// in system UI, so it dials at once when the Android phone is linked (waiting a few seconds for the link
    /// after a cold launch), and asks otherwise.
    func continueActivity(_ activity: NSUserActivity) {
        guard let n = Router.number(from: activity.interaction?.intent) else { return }
        callNow(n)
    }

    /// The number of a call intent from system UI (the first contact's handle), if it is dialable.
    nonisolated static func number(from intent: INIntent?) -> String? {
        let handle = (intent as? INStartCallIntent)?.contacts?.first?.personHandle?.value
            ?? (intent as? INStartAudioCallIntent)?.contacts?.first?.personHandle?.value
        return handle.flatMap(DialLink.dialable)
    }

    /// Half-second checks for the link before `callNow` asks instead (shortened by the unit tests).
    @ObservationIgnored var linkWaitTries = 16

    /// Dials at once if the link comes up within a few seconds, else asks.
    func callNow(_ number: String) {
        Task { @MainActor in
            let m = AppModel.shared
            for _ in 0..<linkWaitTries where !m.linkState.isConnected { try? await Task.sleep(for: .milliseconds(500)) }
            if m.linkState.isConnected && m.callScreen == nil { m.call(number) } else { ask(number) }
        }
    }

    func ask(_ number: String) {
        tab = .keypad
        dialRequest = DialRequest(number: number)
    }

    /// A number to write to (from a bubble's phone-number menu).
    var composeTo: String?
    func compose(to number: String) {
        tab = .messages
        composeTo = number
    }
}

@main
struct TetherApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            // As the unit tests' host the app shows nothing: the tests drive the model, not the screens.
            if AppModel.runningTests { Color.clear } else { content }
        }
    }

    private var content: some View {
        RootView()
            .environment(\.appModel, AppModel.shared)
            .environment(\.router, Router.shared)
            .onOpenURL { Router.shared.open(url: $0) }
            .onContinueUserActivity("INStartCallIntent") { Router.shared.continueActivity($0) }
            .onContinueUserActivity("INStartAudioCallIntent") { Router.shared.continueActivity($0) }
            .onChangeCompat(of: phase) { p in
                AppModel.shared.appActive = p == .active
                if p == .active {
                    let m = AppModel.shared
                    m.calls.checkCallKit()
                    m.requestSync()
                    Microphone.askIfNeeded(paired: m.isPaired, foreground: true)
                    // Coming back to the app during a call opens the call screen, like the Phone app.
                    if let c = m.callScreen, c.state != "ended", c.state != "ringing" {
                        m.callScreenDismissed = false
                        m.showCallScreen = true
                    }
                }
            }
    }
}
