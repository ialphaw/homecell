package app.tether.telecom

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Person
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.telecom.Call
import android.telecom.CallAudioState
import android.telecom.InCallService
import android.telecom.TelecomManager
import android.telecom.VideoProfile
import android.util.Log
import app.tether.R
import app.tether.TetherApp
import app.tether.core.CallInfo
import app.tether.core.OldAndroid
import app.tether.link.LinkLog
import app.tether.ui.CallActivity
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Which call a client's end / reject means: its own id; else, for an id this process never knew (the app
 * restarted mid-call), the only call there is; never another call when the id belongs to a call that ended here.
 */
fun <C> chooseCall(cid: String, calls: Map<String, C>, ended: Set<String>): C? =
    calls[cid] ?: if (cid in ended) null else calls.values.singleOrNull()

/**
 * Calls and their ids. Only [register] adds a call; looking an id up never does. Until 1.3.0 the lookup added any call
 * it did not know: Android delivers a call's state and details callbacks through posted messages, and one that came
 * after onCallRemoved put the ended call back under a new id, where nothing ever removed it (Galaxy A54, 2026-11-29: a
 * call "still going" hours later, the phone's no-call-audio notice and its helper restarts with it).
 */
class CallTable<C : Any>(private val newId: () -> String) {
    private val byId = ConcurrentHashMap<String, C>()
    private val ids = ConcurrentHashMap<C, String>()

    @Synchronized fun register(c: C): String = ids[c] ?: newId().also { ids[c] = it; byId[it] = c }
    fun idOf(c: C): String? = ids[c]
    operator fun get(id: String): C? = byId[id]
    val byIds: Map<String, C> get() = byId
    fun values(): List<C> = byId.values.toList()
    @Synchronized fun remove(c: C): String? = ids.remove(c)?.also { byId.remove(it) }

    /** Removes every call Android no longer has ([live]): returns them with their ids. */
    @Synchronized fun pruneTo(live: Collection<C>): List<Pair<C, String>> {
        val keep = live.toSet()
        return ids.entries.filter { it.key !in keep }.map { it.key to it.value }.onEach { remove(it.first) }
    }
}

/** Tracks live calls (from our InCallService) and executes call actions coming from the iPhone. */
object CallRegistry {
    const val TAG = "Tether"
    private val table = CallTable<Call> { UUID.randomUUID().toString().substring(0, 8) }
    /** Ids of calls already removed, for a late callback's or a screen's last look (never re-added). */
    private val goneIds = java.util.Collections.synchronizedMap(java.util.WeakHashMap<Call, String>())
    private val listeners = CopyOnWriteArrayList<(CallInfo) -> Unit>()
    @Volatile var service: TetherInCallService? = null
    private val main = Handler(Looper.getMainLooper())
    lateinit var app: TetherApp

    fun addListener(l: (CallInfo) -> Unit) { listeners.add(l) }

    /** The id of a call this registry knows (or knew); never adds the call. */
    fun cidOf(c: Call): String = table.idOf(c) ?: goneIds[c] ?: "gone"

    /** Whether [c] is a call this registry tracks now (a late callback for a removed call is not). */
    fun isTracked(c: Call): Boolean = table.idOf(c) != null

    fun list(): List<CallInfo> { prune(); return table.values().map(::info) }

    /** Exactly this call (no "the only call" fallback), and only on Tether's own test line: what a test client may touch. */
    fun isTestCall(ctx: android.content.Context, cid: String): Boolean =
        table[cid]?.details?.accountHandle == TestConnectionService.handle(ctx)

    fun active(): List<Call> { prune(); return table.values() }

    fun hasActiveCall() = active().any { it.stateCompat() == Call.STATE_ACTIVE }

    /**
     * Audio is bridged while a call is active or on hold, and also while an outgoing call is dialing,
     * so the iPhone hears the network's ringback.
     */
    fun wantsAudio() = active().any {
        when (it.stateCompat()) {
            Call.STATE_ACTIVE, Call.STATE_HOLDING -> true
            Call.STATE_DIALING, Call.STATE_CONNECTING, Call.STATE_PULLING_CALL -> it.isOutgoing()
            else -> false
        }
    }

    internal fun added(c: Call) {
        table.register(c)
        c.registerCallback(callback)
        publish(c)
    }

    internal fun removed(c: Call) {
        c.unregisterCallback(callback)
        // Calls never registered (blocked callers, other apps' VoIP calls) end without telling anyone.
        val cid = table.remove(c) ?: run { firstOutgoing.remove(c); return }
        ended(c, cid)
    }

    private fun ended(c: Call, cid: String) {
        goneIds[c] = cid
        endedIds.add(cid)
        endRequestedIds.remove(cid)
        listeners.forEach { it(info(c, cid).copy(state = "ended")) }
        firstOutgoing.remove(c)
        progress.forget(cid)
    }

    /** Whether the far end of each outgoing call rings (`alerting` in its state). */
    internal val progress = CallProgress()

    private val dialingStates = setOf(Call.STATE_DIALING, Call.STATE_CONNECTING, Call.STATE_PULLING_CALL)

    private fun onTestLine(c: Call) = runCatching { c.details.accountHandle == TestConnectionService.handle(app) }.getOrDefault(false)

    /** The outgoing call still dialing, on a SIM or on the test line ([testLine]); null when there is none or several. */
    private fun dialingOut(testLine: Boolean): Call? =
        active().singleOrNull { it.isOutgoing() && it.stateCompat() in dialingStates && onTestLine(it) == testLine }

    /**
     * The helper's precise call state (INFO `precise` `{sub, fg, …}`): a SIM's foreground call changed. "alerting" (the
     * far end rings) and "dialing" mark the outgoing SIM call; its state goes out again when its `alerting` changed.
     */
    fun precise(p: org.json.JSONObject) = main.post { noteProgress(dialingOut(testLine = false), p.optString("fg"), early = true) }

    /** The test line's stand-in for the network's progress (debug hooks only): [fg] for its outgoing call. */
    fun testProgress(fg: String) = main.post { noteProgress(dialingOut(testLine = true), fg, early = false) }

    private fun noteProgress(c: Call?, fg: String, early: Boolean) {
        val cid = c?.let { table.idOf(it) }
        if (cid == null && !early) return
        if (progress.note(cid, fg, android.os.SystemClock.elapsedRealtime()) && c != null && cid != null) {
            LinkLog.add("call $cid: " + if (fg == "alerting") "the far end rings (alerting)" else "the network dials (precise state $fg)")
            publish(c)
        }
    }

    /**
     * Drops calls Android no longer has: the in-call service's own list is the truth (no service bound: Telecom has no
     * calls). A safety net behind [removed], so a missed removal can never leave a call "going" for hours.
     */
    private fun prune() {
        // Read off the main thread too (audio control): a list Telecom changes meanwhile is skipped, not trusted.
        val live = runCatching { service?.calls?.toList() ?: emptyList() }.getOrNull() ?: return
        for ((c, cid) in table.pruneTo(live)) {
            Log.w(TAG, "call $cid is gone from Android without a removal: ended")
            runCatching { c.unregisterCallback(callback) }
            ended(c, cid)
        }
    }

    /** Before Android 10: whether each call is outgoing, fixed by the state it was first seen in (see [isOutgoing]). */
    private val firstOutgoing = ConcurrentHashMap<Call, Boolean>()
    internal fun firstSeenOutgoing(c: Call): Boolean = firstOutgoing.getOrPut(c) { OldAndroid.outgoingFromFirstState(c.stateCompat()) }

    /** Ids of calls that ended in this process: a late end / reject for one of them must not hit another call. */
    private val endedIds = java.util.Collections.newSetFromMap(ConcurrentHashMap<String, Boolean>())
    /** Calls Telecom has been asked to disconnect; a subsequent answer must not put one on hold. */
    private val endRequestedIds = ConcurrentHashMap.newKeySet<String>()

    private val callback = object : Call.Callback() {
        override fun onStateChanged(call: Call, state: Int) = publish(call)
        override fun onDetailsChanged(call: Call, details: Call.Details) = publish(call)
    }

    private fun publish(c: Call) {
        if (!isTracked(c)) return   // a callback posted before the call was removed (see CallTable)
        val i = info(c)
        listeners.forEach { it(i) }
    }

    fun stateName(s: Int) = when (s) {
        Call.STATE_RINGING -> "ringing"
        Call.STATE_DIALING, Call.STATE_PULLING_CALL -> "dialing"
        Call.STATE_ACTIVE -> "active"
        Call.STATE_HOLDING -> "holding"
        Call.STATE_DISCONNECTED, Call.STATE_DISCONNECTING -> "ended"
        else -> "connecting"
    }

    fun info(c: Call, cid: String = cidOf(c)): CallInfo {
        val d = c.details
        val num = d.handle?.schemeSpecificPart ?: ""
        // No contacts query here: this runs on the ring path. The iPhone resolves names from its synced contacts.
        val name = (if (Build.VERSION.SDK_INT >= 30) d.contactDisplayName else null)?.takeIf { it.isNotBlank() } ?: d.callerDisplayName?.takeIf { it.isNotBlank() }
        val dir = if (c.isOutgoing()) "out" else "in"
        val state = c.stateCompat()
        val alerting = progress.alerting(cid, c.isOutgoing() && state in dialingStates, android.os.SystemClock.elapsedRealtime(),
            adoptEarly = !onTestLine(c))
        return CallInfo(cid, num, name, stateName(state), dir, app.sims.subFor(d.accountHandle),
            d.connectTimeMillis.takeIf { it > 0 }, d.disconnectCause?.reason?.takeIf { it.isNotBlank() },
            d.can(Call.Details.CAPABILITY_HOLD), d.disconnectCause?.let { CallTone.of(it.tone) }, alerting)
    }

    /**
     * Answers [cid]; right after a client ended the other call (the iPhone's End & Accept: `call.end`, then
     * `call.answer`), only once that call is gone, as [endActiveAndAnswer] does.
     */
    fun answer(cid: String): Boolean {
        val ringing = table[cid] ?: return false
        val ending = table.values().filter { call ->
            call !== ringing && table.idOf(call)?.let(endRequestedIds::contains) == true &&
                call.stateCompat() != Call.STATE_DISCONNECTED
        }
        if (ending.isEmpty()) {
            ringing.answer(VideoProfile.STATE_AUDIO_ONLY)
        } else {
            answerAfterCallsEnd(ringing, ending, disconnectOthers = false)
        }
        return true
    }

    /** The call for an id from a client; if the id is unknown (e.g. the Android phone app restarted) but only one call exists, that one. */
    private fun callFor(cid: String): Call? = chooseCall(cid, table.byIds, endedIds)?.also { if (table[cid] == null) Log.w(TAG, "call $cid unknown, using the only call") }

    /** Disconnects [c] and remembers that its end was asked for, until it is gone ([answer] waits for it). */
    private fun requestDisconnect(c: Call) {
        table.idOf(c)?.let(endRequestedIds::add)
        c.disconnect()
    }

    /** Reject a ringing call; a call that is no longer ringing is ended instead (the client's view was late). */
    fun reject(cid: String): Boolean {
        val c = callFor(cid) ?: return false
        if (c.stateCompat() == Call.STATE_RINGING) c.reject(false, null) else requestDisconnect(c)
        return true
    }

    /** End a call; a call still ringing is rejected (disconnect would only silence it on some builds). */
    fun end(cid: String): Boolean {
        val c = callFor(cid) ?: return false
        if (c.stateCompat() == Call.STATE_RINGING) c.reject(false, null) else requestDisconnect(c)
        Log.i(TAG, "end requested for $cid (${stateName(c.stateCompat())})")
        return true
    }
    fun hold(cid: String, on: Boolean) = table[cid]?.let { if (on) it.hold() else it.unhold() } != null

    fun dtmf(cid: String, digit: Char): Boolean {
        val c = table[cid] ?: table.values().firstOrNull { it.stateCompat() == Call.STATE_ACTIVE } ?: return false
        if (digit !in "0123456789*#") return false
        c.playDtmfTone(digit)
        main.postDelayed({ c.stopDtmfTone() }, 180)
        return true
    }

    fun mute(on: Boolean) = service?.setMuted(on) != null
    fun isMuted(): Boolean = service?.callAudioState?.isMuted == true

    fun speaker(on: Boolean) =
        service?.setAudioRoute(if (on) CallAudioState.ROUTE_SPEAKER else CallAudioState.ROUTE_WIRED_OR_EARPIECE) != null

    /** The calls' audio now: its route, the routes Telecom offers and the microphone mute; null without a bound service. */
    class AudioNow(val route: Int, val mask: Int, val muted: Boolean)
    fun audioNow(): AudioNow? = service?.callAudioState?.let { AudioNow(it.route, it.supportedRouteMask, it.isMuted) }

    /** Earpiece / wired headset, speaker or Bluetooth ([CallScreen.routes]). */
    fun route(r: Int) = service?.setAudioRoute(r) != null

    /** Telecom waits for the phone app to pick the SIM for this outgoing call (dual SIM set to "ask every time"). */
    fun needsAccount(cid: String): Boolean = table[cid]?.stateCompat() == Call.STATE_SELECT_PHONE_ACCOUNT

    /** The SIM ([sub]) for a call waiting for one ([needsAccount]). */
    fun selectAccount(cid: String, sub: Int): Boolean {
        val c = table[cid] ?: return false
        val h = app.sims.accountFor(sub) ?: return false
        c.phoneAccountSelected(h, false)
        return true
    }

    /**
     * Answers [ringing] once [others] are gone (disconnected first with [disconnectOthers]), or after 2 s at the latest:
     * answered while another call is still up, Telecom puts that call on hold instead of letting it end.
     */
    private fun answerAfterCallsEnd(ringing: Call, others: List<Call>, disconnectOthers: Boolean) {
        if (others.isEmpty()) {
            if (isTracked(ringing) && ringing.stateCompat() == Call.STATE_RINGING) ringing.answer(VideoProfile.STATE_AUDIO_ONLY)
            return
        }
        val done = java.util.concurrent.atomic.AtomicBoolean(false)
        val watchers = ArrayList<Pair<Call, Call.Callback>>()
        val go = Runnable {
            if (!done.compareAndSet(false, true)) return@Runnable
            watchers.forEach { (c, cb) -> runCatching { c.unregisterCallback(cb) } }
            if (isTracked(ringing) && ringing.stateCompat() == Call.STATE_RINGING) ringing.answer(VideoProfile.STATE_AUDIO_ONLY)
        }
        for (o in others) {
            val cb = object : Call.Callback() {
                override fun onStateChanged(call: Call, state: Int) {
                    if (others.all { it.stateCompat() == Call.STATE_DISCONNECTED || !isTracked(it) }) main.post(go)
                }
            }
            o.registerCallback(cb, main)
            watchers.add(o to cb)
        }
        if (disconnectOthers) others.forEach(::requestDisconnect)
        if (others.all { it.stateCompat() == Call.STATE_DISCONNECTED || !isTracked(it) }) main.post(go)
        main.postDelayed(go, 2000)
    }

    /**
     * Call waiting, "end and answer": ends the active call(s), then answers [cid] once they are gone (answering at once
     * would put the active call on hold instead), or after 2 s at the latest. Runs on the main thread.
     */
    fun endActiveAndAnswer(cid: String): Boolean {
        val ringing = table[cid] ?: return false
        val others = table.values().filter { it !== ringing && it.stateCompat() in setOf(Call.STATE_ACTIVE, Call.STATE_DIALING, Call.STATE_CONNECTING) }
        if (others.isEmpty()) return answer(cid)
        answerAfterCallsEnd(ringing, others, disconnectOthers = true)
        Log.i(TAG, "end and answer: ${others.size} call(s) ended for $cid")
        return true
    }

    /** Places a real cellular call. [dryRun] validates without dialing. */
    @SuppressLint("MissingPermission")
    fun dial(ctx: Context, number: String, sub: Int?, dryRun: Boolean = false): String? {
        val clean = number.filter { it.isDigit() || it in "+*#," }
        if (clean.isEmpty()) return "empty number"
        val extras = Bundle()
        app.sims.accountFor(sub)?.let { extras.putParcelable(TelecomManager.EXTRA_PHONE_ACCOUNT_HANDLE, it) }
        if (dryRun) return null
        return try {
            ctx.getSystemService(TelecomManager::class.java).placeCall(Uri.fromParts("tel", clean, null), extras)
            null
        } catch (t: Throwable) {
            t.message ?: t.javaClass.simpleName
        }
    }
}

/** Default-dialer in-call service: owns call control, the on-device call screen and the call notification. */
class TetherInCallService : InCallService() {
    override fun onCreate() {
        super.onCreate()
        CallRegistry.service = this
    }

    override fun onDestroy() {
        if (CallRegistry.service === this) CallRegistry.service = null
        super.onDestroy()
    }

    override fun onCallAdded(call: Call) {
        val d = call.details
        if (d.hasProperty(Call.Details.PROPERTY_SELF_MANAGED) && d.accountHandle?.componentName?.packageName != packageName) {
            return // another app's VoIP call; it has its own UI
        }
        // Last line of defence for blocked callers (screening normally stops them first): no ring, no forwarding.
        if (call.stateCompat() in setOf(Call.STATE_NEW, Call.STATE_RINGING) && !call.isOutgoing() &&
            runCatching { (application as TetherApp).lists.isBlocked(d.handle?.schemeSpecificPart ?: "") }.getOrDefault(false)) {
            Log.i(CallRegistry.TAG, "blocked caller: rejected without ringing")
            call.reject(false, null)
            return
        }
        Log.i(CallRegistry.TAG, "call added state=${CallRegistry.stateName(call.stateCompat())} (${call.stateCompat()}) out=${call.isOutgoing()} handle=${d.handle != null}")
        CallRegistry.added(call)
        call.registerCallback(uiCallback)
        showCallUi()
        // A call dialed on this phone itself (Tether's dial pad, Samsung's, a tel: link) opens the call screen at once,
        // as any phone app does: the notification's full-screen intent does that only while the phone is locked. Not
        // for a client's dial (the client has the call), an MMI code (telephony shows its answer) or the test line.
        val info = CallRegistry.info(call)
        if (call.isOutgoing() && !CallScreen.isMmi(info.num) && !CallRegistry.isTestCall(this, info.cid) &&
            runCatching { (application as TetherApp).hub.callOnPhone() }.getOrDefault(true)) openCallScreen(false)
    }

    private val uiCallback = object : Call.Callback() {
        override fun onStateChanged(call: Call, state: Int) {
            // Not for a call already removed: a late callback re-posted its ongoing-call notification (see CallTable).
            if (state == Call.STATE_DISCONNECTED || !CallRegistry.isTracked(call)) return
            showCallUi()
        }
    }

    override fun onCallRemoved(call: Call) {
        call.unregisterCallback(uiCallback)
        CallRegistry.removed(call)
        // The notification follows the call that is left: a declined waiting call left its Answer / Decline behind.
        showCallUi()
    }

    /** Telecom's "show the call screen" (another app's in-call button, TelecomManager.showInCallScreen). */
    override fun onBringToForeground(showDialpad: Boolean) = openCallScreen(showDialpad)

    private fun openCallScreen(keypad: Boolean) {
        runCatching {
            startActivity(Intent(this, CallActivity::class.java).putExtra("keypad", keypad).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        }.onFailure { Log.w(CallRegistry.TAG, "call screen not opened: ${it.javaClass.simpleName}") }
    }

    /**
     * The call notification, for the call the screen shows ([CallScreen.main]: the ringing one, else the active one);
     * none once no call is left. An MMI code's short call gets none (telephony shows the code's answer).
     */
    private fun showCallUi() {
        val nm = getSystemService(NotificationManager::class.java)
        val info = CallScreen.main(CallRegistry.list()) ?: run { nm.cancel(NOTIF_CALL); return }
        val open = PendingIntent.getActivity(this, 1, Intent(this, CallActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK), PendingIntent.FLAG_IMMUTABLE)
        // The pop-up: the same screen, marked as opened by itself so it closes again once the call is bridged and the
        // owner chose not to see it. The ongoing call notification (with its buttons) stays either way.
        val popup = PendingIntent.getActivity(this, 5, Intent(this, CallActivity::class.java).putExtra("auto", true)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK), PendingIntent.FLAG_IMMUTABLE)
        val showScreen = runCatching { (application as TetherApp).hub.showsCallScreen() }.getOrDefault(true)
        val callStyle = CallNotice.usesCallStyle(Build.VERSION.SDK_INT, fullScreen = showScreen)
        try {
            nm.notify(NOTIF_CALL, callNotification(info, open, popup.takeIf { showScreen }, callStyle))
        } catch (e: RuntimeException) {
            // Never let the notification end the app: its Bluetooth link and the call's audio go with it (issue #43).
            Log.w(CallRegistry.TAG, "call notification refused: ${e.message}")
            if (callStyle) runCatching { nm.notify(NOTIF_CALL, callNotification(info, open, popup.takeIf { showScreen }, false)) }
        }
    }

    private fun callNotification(info: CallInfo, open: PendingIntent, popup: PendingIntent?, callStyle: Boolean): Notification {
        val who = info.name ?: info.num.ifEmpty { getString(R.string.unknown_caller) }
        val b = Notification.Builder(this, TetherApp.CH_CALLS)
            .setSmallIcon(R.drawable.ic_tether)
            .setContentIntent(open)
            .setCategory(Notification.CATEGORY_CALL)
            .setOngoing(true)
        if (popup != null) b.setFullScreenIntent(popup, true)
        if (callStyle && Build.VERSION.SDK_INT >= 31) {
            val person = Person.Builder().setName(who).setImportant(true).build()
            b.setStyle(if (info.state == "ringing") {
                Notification.CallStyle.forIncomingCall(person, action("decline", info.cid, 2), answerAction(info.cid))
            } else {
                Notification.CallStyle.forOngoingCall(person, action("end", info.cid, 4))
            })
        } else {
            // Android 8-11 have no CallStyle, and Android 12+ allows it only with the full-screen intent (CallNotice):
            // a plain call notification with the same buttons.
            b.setContentTitle(who).setContentText(getString(if (info.state == "ringing") R.string.call_incoming else R.string.call_ongoing))
            val acts = if (info.state == "ringing") listOf("decline", "answer") else listOf("end")
            for (a in acts) {
                val label = getString(when (a) { "decline" -> R.string.call_decline; "answer" -> R.string.call_answer; else -> R.string.call_end })
                val pi = if (a == "answer") answerAction(info.cid) else action(a, info.cid, if (a == "decline") 2 else 4)
                b.addAction(Notification.Action.Builder(null, label, pi).build())
            }
        }
        return b.build()
    }

    /** Answer opens the call screen (over the lock screen too: showWhenLocked), as every phone app does. */
    private fun answerAction(cid: String) = PendingIntent.getActivity(this, 3,
        Intent(this, CallActivity::class.java).putExtra("action", "answer").putExtra("cid", cid)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

    /** Decline and End act without opening a screen (the phone may be locked, or in a bag). */
    private fun action(a: String, cid: String, code: Int) = PendingIntent.getBroadcast(this, code,
        Intent(this, CallActionReceiver::class.java).putExtra("action", a).putExtra("cid", cid),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

    companion object { const val NOTIF_CALL = 20 }
}

/** The call notification's Decline and End buttons. */
class CallActionReceiver : android.content.BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val cid = intent.getStringExtra("cid") ?: return
        when (intent.getStringExtra("action")) {
            "decline" -> CallRegistry.reject(cid)
            "end" -> CallRegistry.end(cid)
        }
    }
}

/** Whether the call is outgoing: `Call.Details.getCallDirection` from Android 10; before, the state it was first seen in. */
fun Call.isOutgoing(): Boolean =
    if (Build.VERSION.SDK_INT >= 29) details.callDirection == Call.Details.DIRECTION_OUTGOING else CallRegistry.firstSeenOutgoing(this)

/** The call's state: `Call.Details.getState` only exists from Android 12, `Call.getState` is deprecated there. */
fun Call.stateCompat(): Int =
    if (Build.VERSION.SDK_INT >= 31) details.state else @Suppress("DEPRECATION") state
