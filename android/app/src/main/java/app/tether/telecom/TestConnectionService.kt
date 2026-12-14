package app.tether.telecom

import android.content.ComponentName
import android.content.Context
import android.net.Uri
import android.os.Bundle
import android.media.ToneGenerator
import android.telecom.Connection
import android.telecom.ConnectionRequest
import android.telecom.ConnectionService
import android.telecom.DisconnectCause
import android.telecom.PhoneAccount
import android.telecom.PhoneAccountHandle
import android.telecom.TelecomManager
import android.util.Log

/**
 * A self-managed fake phone line for end-to-end tests of the call path (InCallService → BLE →
 * CallKit) without the cellular network. Self-managed calls are not written to the call log.
 * Driven only by adb through DebugReceiver.
 */
class TestConnectionService : ConnectionService() {
    override fun onCreateIncomingConnection(account: PhoneAccountHandle?, request: ConnectionRequest): Connection {
        val num = request.extras?.getString("num")
            ?: request.extras?.getBundle(TelecomManager.EXTRA_INCOMING_CALL_EXTRAS)?.getString("num") ?: "5550100"
        return FakeConnection().apply {
            setAddress(Uri.fromParts("tel", num, null), TelecomManager.PRESENTATION_ALLOWED)
            setCallerDisplayName("Homecell test", TelecomManager.PRESENTATION_ALLOWED)
            setRinging()
            track(this)
        }
    }

    override fun onCreateOutgoingConnection(account: PhoneAccountHandle?, request: ConnectionRequest): Connection =
        FakeConnection().apply {
            setAddress(request.address, TelecomManager.PRESENTATION_ALLOWED)
            setDialing()
            track(this)
            // A fake busy / failed call (debug hook `fake_outgoing … busy`): it rings out a while, then ends with that tone.
            val end = CallTone.fakeEnd(nextOutgoingEnd.also { nextOutgoingEnd = null })
            val main = android.os.Handler(mainLooper)
            // The network's progress as a SIM call's precise state would give it (`fake_outgoing … alerting [ms]` /
            // `silent` / `none`); without one the test line reports none and is answered after 1.5 s as before.
            val progress = FakeProgress.of(nextOutgoingProgress.also { nextOutgoingProgress = null })
            progress?.dialingMs?.let { ms -> main.postDelayed({ if (state == Connection.STATE_DIALING) CallRegistry.testProgress("dialing") }, ms) }
            progress?.alertingMs?.let { ms -> main.postDelayed({ if (state == Connection.STATE_DIALING) CallRegistry.testProgress("alerting") }, ms) }
            if (end != null) main.postDelayed({ if (state == Connection.STATE_DIALING) finish(end.first, end.second) }, 4000)
            else if (progress == null) main.postDelayed({ setActive() }, 1500)
            else main.postDelayed({ if (state == Connection.STATE_DIALING) setActive() }, progress.answerMs)
        }

    class FakeConnection : Connection() {
        init {
            connectionProperties = PROPERTY_SELF_MANAGED
            connectionCapabilities = CAPABILITY_HOLD or CAPABILITY_SUPPORT_HOLD or CAPABILITY_MUTE
            audioModeIsVoip = true
        }
        override fun onAnswer() { setActive() }
        override fun onReject() = finish(DisconnectCause.REJECTED)
        override fun onDisconnect() = finish(DisconnectCause.LOCAL)
        override fun onAbort() = finish(DisconnectCause.CANCELED)
        override fun onHold() { setOnHold() }
        override fun onUnhold() { setActive() }
        override fun onPlayDtmfTone(c: Char) { Log.i("Tether", "fake line DTMF $c") }
        /** [tone]: the ToneGenerator tone Android's phone app would play for this end (clients get it as `tone`). */
        fun finish(cause: Int, tone: Int = CallTone.NONE) {
            setDisconnected(DisconnectCause(cause, null, null, null, tone))
            destroy()
            live.remove(this)
        }
    }

    companion object {
        const val ID = "tether-test"
        /** Test-line calls still up, oldest first: with call waiting there are two. */
        private val live = java.util.concurrent.CopyOnWriteArrayList<FakeConnection>()
        /** The newest test-line call still up. */
        val current: FakeConnection? get() = live.lastOrNull()
        internal fun track(c: FakeConnection) { live.add(c) }
        /** The next test-line outgoing call ends with this tone instead of being answered ("busy", "congestion", "ended"). */
        @Volatile var nextOutgoingEnd: String? = null
        /** The next test-line outgoing call's fake network progress ([FakeProgress.of]: "alerting:<ms>", "silent", "none"). */
        @Volatile var nextOutgoingProgress: String? = null

        fun handle(ctx: Context) = PhoneAccountHandle(ComponentName(ctx, TestConnectionService::class.java), ID)

        fun register(ctx: Context) {
            val acct = PhoneAccount.builder(handle(ctx), "Homecell test line")
                .setCapabilities(PhoneAccount.CAPABILITY_SELF_MANAGED)
                .addSupportedUriScheme(PhoneAccount.SCHEME_TEL)
                .build()
            ctx.getSystemService(TelecomManager::class.java).registerPhoneAccount(acct)
        }

        fun ringIn(ctx: Context, num: String) {
            register(ctx)
            val extras = Bundle().apply {
                putBundle(TelecomManager.EXTRA_INCOMING_CALL_EXTRAS, Bundle().apply { putString("num", num) })
            }
            ctx.getSystemService(TelecomManager::class.java).addNewIncomingCall(handle(ctx), extras)
        }

        /** The only numbers the test line dials out to: +10000000001 … +10000000009, exactly. */
        fun dialable(num: String) = Regex("\\+1000000000[1-9]").matches(num)

        /**
         * Ends the newest test-line call still up as the far end; [tone] ("busy", "congestion", "ended") as the network
         * would end it. With two calls (call waiting) a second use ends the other one. False when no test call is up.
         */
        fun endCurrent(tone: String? = null): Boolean {
            val c = current ?: return false
            val end = CallTone.fakeEnd(tone)
            if (end == null) c.finish(DisconnectCause.REMOTE) else c.finish(end.first, end.second)
            return true
        }

        /**
         * An outgoing call on the test line: placed with this self-managed account's handle, so Telecom hands it to
         * this ConnectionService only (a self-managed account never reaches a SIM). Test-range numbers only.
         */
        fun dialOut(ctx: Context, num: String) {
            require(dialable(num)) { "test numbers +1000000000x only" }
            register(ctx)
            val extras = Bundle().apply { putParcelable(TelecomManager.EXTRA_PHONE_ACCOUNT_HANDLE, handle(ctx)) }
            ctx.getSystemService(TelecomManager::class.java).placeCall(Uri.fromParts("tel", num, null), extras)
        }
    }
}

/**
 * A test-line outgoing call's fake network progress (debug hook `fake_outgoing … alerting [ms] | silent | none`), for
 * the clients' ringback (`alerting`, protocol §5): the precise state "dialing" after [dialingMs], "alerting" after
 * [alertingMs], answered after [answerMs]. `alerting <ms>`: the far end rings after ms (default 2000), answered 4 s
 * later; `silent`: the network never says it rings (clients stay silent), answered after 6 s; `none`: no progress at all,
 * as from a phone without precise call state (clients ring back after their fallback), answered after 6 s.
 */
data class FakeProgress(val dialingMs: Long?, val alertingMs: Long?, val answerMs: Long) {
    companion object {
        fun of(spec: String?): FakeProgress? {
            val s = spec?.trim()?.lowercase() ?: return null
            return when {
                s == "silent" -> FakeProgress(300, null, 6000)
                s == "none" -> FakeProgress(null, null, 6000)
                s == "alerting" || s.startsWith("alerting:") -> {
                    val ms = s.substringAfter(':', "").toLongOrNull()?.coerceIn(500, 20_000) ?: 2000
                    FakeProgress(300, ms, ms + 4000)
                }
                else -> null
            }
        }
    }
}
