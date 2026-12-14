package app.tether.data

import android.content.Context
import app.tether.TetherApp
import app.tether.adb.Adb
import android.os.Handler
import android.os.Looper
import android.telephony.SubscriptionManager
import android.telephony.TelephonyManager
import org.json.JSONObject
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/** Carrier (USSD) codes such as *123#: validation shared by the message handler and the debug hook. */
object UssdCode {
    private val re = Regex("^[*#][0-9*#]{1,30}#$")
    fun valid(code: String) = re.matches(code)
}

/** Sends one USSD request on a chosen SIM and waits (at most 30 s) for the carrier's answer. Blocks: call off the hub thread. */
class Ussd(private val ctx: Context) {
    companion object { const val TIMEOUT_S = 30L }

    /** `{ok, text?, err?}`. Never throws. */
    fun send(code: String, sub: Int?): JSONObject {
        if (!UssdCode.valid(code)) return JSONObject().put("ok", false).put("err", "Not a carrier code (like *123#)")
        return try {
            val tm = ctx.getSystemService(TelephonyManager::class.java)
            val t = if (sub != null && sub != SubscriptionManager.INVALID_SUBSCRIPTION_ID) tm.createForSubscriptionId(sub) else tm
            val done = CountDownLatch(1)
            val out = AtomicReference<JSONObject>()
            t.sendUssdRequest(code, object : TelephonyManager.UssdResponseCallback() {
                override fun onReceiveUssdResponse(telephonyManager: TelephonyManager, request: String, response: CharSequence) {
                    out.set(JSONObject().put("ok", true).put("text", response.toString())); done.countDown()
                }
                override fun onReceiveUssdResponseFailed(telephonyManager: TelephonyManager, request: String, failureCode: Int) {
                    val why = if (failureCode == TelephonyManager.USSD_ERROR_SERVICE_UNAVAIL) "The network has no service for this code" else UssdRoute.REFUSED
                    out.set(JSONObject().put("ok", false).put("err", why)); done.countDown()
                }
            }, Handler(Looper.getMainLooper()))
            if (done.await(TIMEOUT_S, TimeUnit.SECONDS)) out.get() else JSONObject().put("ok", false).put("err", "The carrier did not answer in 30 seconds")
        } catch (e: SecurityException) {
            JSONObject().put("ok", false).put("err", "Android denied the request (phone permission)")
        } catch (t: Throwable) {
            JSONObject().put("ok", false).put("err", t.message ?: t.javaClass.simpleName)
        }
    }
}

/**
 * Which way a SIM's codes go (pure, tested). Android's background API ([Ussd]) stays the default: it needs no screen
 * and works while the phone is locked in a bag. A SIM whose carrier refused that API [REFUSALS] times in a row is
 * remembered, and its codes are dialed as the phone's own dialer does ([UssdDialer], needs Tether's adb). An answer
 * through the API sets the count back. Never both for one code: a code sent twice could buy a package twice.
 */
object UssdRoute {
    const val REFUSED = "The carrier refused the code"
    const val REFUSALS = 2

    fun key(sub: Int?) = "ussd_refused_${sub ?: -1}"

    /** Whether this SIM's codes are dialed: refused often enough, and Tether's adb can read the phone's dialog. */
    fun dial(refusedInARow: Int, adb: Boolean) = adb && refusedInARow >= REFUSALS

    /** The count after a background answer [r]: up on a refusal, 0 on an answer, unchanged otherwise (no service, a timeout). */
    fun after(refusedInARow: Int, r: JSONObject): Int = when {
        r.optBoolean("ok") -> 0
        r.optString("err") == REFUSED -> refusedInARow + 1
        else -> refusedInARow
    }

    /** What a client is told after a refusal ([count]: refusals in a row now, [adb]: Tether's adb is paired). */
    fun refusedNote(count: Int, adb: Boolean): String = when {
        !adb -> "$REFUSED. Some carriers answer only codes dialed on the phone: with Wireless debugging paired in Homecell, " +
            "Homecell dials them after $REFUSALS refusals"
        count >= REFUSALS -> "$REFUSED. Send it again: from now on Homecell dials codes on this SIM as the phone's own dialer " +
            "does and reads the answer from its screen"
        else -> "$REFUSED. If it refuses once more, Homecell dials codes on this SIM as the phone's own dialer does"
    }
}

/**
 * Reads the phone's own USSD dialog from a `uiautomator dump` (the phone service draws it: com.android.phone, or a
 * maker's telephony UI). Pure, so the parsing is tested without a phone.
 */
object UssdScreen {
    /** The packages that draw USSD dialogs: AOSP's phone service, Samsung's telephony UI, some makers' MMS app. */
    private val phonePkg = Regex("package=\"(com\\.android\\.phone|com\\.samsung[^\"]*tele[^\"]*|com\\.android\\.mms[^\"]*)\"")
    private val node = Regex("<node [^>]*>")

    /** The dialog's nodes (of the phone's packages only). */
    fun nodes(xml: String): List<String> = node.findAll(xml).map { it.value }.filter { phonePkg.containsMatchIn(it) }.toList()

    fun attr(n: String, k: String): String = Regex("$k=\"([^\"]*)\"").find(n)?.groupValues?.get(1).orEmpty()

    /** The dialog's message (the carrier's answer, or "USSD code running…"), if one shows. */
    fun text(xml: String): String? {
        val ns = nodes(xml)
        val msg = ns.firstOrNull { attr(it, "resource-id").endsWith("id/message") }?.let { attr(it, "text") }
            ?: ns.filter { attr(it, "class") != "android.widget.EditText" }.map { attr(it, "text") }.filter { it.length > 12 }.maxByOrNull { it.length }
        return msg?.takeIf { it.isNotBlank() }?.let(::unescape)
    }

    /** What the menu's text field holds (a typed reply), or null without a field. */
    fun field(xml: String): String? = nodes(xml).firstOrNull { attr(it, "class") == "android.widget.EditText" }?.let { unescape(attr(it, "text")) }

    /** Whether the dialog waits for a reply (a menu: it has a text field). */
    fun waitsForReply(xml: String): Boolean = nodes(xml).any { attr(it, "class") == "android.widget.EditText" }

    /** The centre of the dialog's button [id] ("button1": Send / OK, "button2": Cancel), or of its text field (null id). */
    fun centre(xml: String, id: String?): Pair<Int, Int>? {
        val n = nodes(xml).firstOrNull { if (id == null) attr(it, "class") == "android.widget.EditText" else attr(it, "resource-id").endsWith("id/$id") }
            ?: return null
        val g = Regex("\\[(\\d+),(\\d+)\\]\\[(\\d+),(\\d+)\\]").find(attr(n, "bounds"))?.groupValues ?: return null
        return (g[1].toInt() + g[3].toInt()) / 2 to (g[2].toInt() + g[4].toInt()) / 2
    }

    private fun unescape(s: String) = s.replace("&#10;", "\n").replace("&quot;", "\"").replace("&apos;", "'")
        .replace("&lt;", "<").replace("&gt;", ">").replace("&amp;", "&")

    /**
     * Dialogs of the phone service (USSD answers and menus) that are open, from `dumpsys window windows`: 0.1 s, where a
     * screen dump takes about 3 s. Open is `mViewVisibility=0x0`; a dialog stays open, hidden, while the screen is off.
     */
    fun openPhoneDialogs(dumpsys: String): Int {
        var count = 0
        var inPhone = false
        for (line in dumpsys.lineSequence()) {
            if (line.trimStart().startsWith("Window #")) inPhone = line.contains(" u0 com.android.phone}")
            else if (inPhone && line.contains("mViewVisibility=0x0")) { count++; inPhone = false }
        }
        return count
    }

    /** A reply typed into a menu: digits, * # + only (it goes through `input text`). */
    fun validReply(t: String) = Regex("^[0-9*#+]{1,40}$").matches(t)
}

/**
 * USSD the way the phone's own dialer runs it, for carriers that refuse Android's background USSD API (the user's
 * carrier answered "refused" there but answers a dialed code) and for menus: the code is dialed on the SIM's calling
 * account, the phone service's USSD dialog is read through Tether's adb (uiautomator), a final answer is closed (OK),
 * a menu stays open for [reply] / [cancel]. Needs Tether's adb (Wireless debugging paired). Blocks: call off the hub
 * thread, one at a time.
 */
class UssdDialer(private val app: TetherApp) {
    private val tmp = "/data/local/tmp/tether_ussd.xml"

    /**
     * Keeps the screen on while the carrier's menu waits for the client's reply: on a locked Samsung the screen went off
     * 10 s after the menu showed, and Android cancelled the menu with it (owner's A54, 2026-12-01, `*1#`). At most
     * [MENU_SCREEN_MS]; released as soon as the menu ends or is cancelled.
     */
    private var screen: android.os.PowerManager.WakeLock? = null

    @Suppress("DEPRECATION")   // the only way to keep the display (not just the CPU) on from a service
    @Synchronized private fun holdScreen(on: Boolean) {
        screen?.let { if (it.isHeld) it.release() }
        screen = null
        if (!on) return
        val pm = app.getSystemService(android.os.PowerManager::class.java)
        screen = pm.newWakeLock(android.os.PowerManager.SCREEN_DIM_WAKE_LOCK or android.os.PowerManager.ACQUIRE_CAUSES_WAKEUP,
            "tether:ussd-menu").apply { setReferenceCounted(false); acquire(MENU_SCREEN_MS) }
    }

    /** Whether Tether's adb can drive the phone's USSD dialog now. */
    fun available(): Boolean = runCatching { Adb.get(app).ensureConnected() }.getOrDefault(false)

    private fun sh(cmd: String): String = app.adbShell(cmd)
    /**
     * The screen as uiautomator sees it, woken first (same shell command, no extra round trip): a locked phone's screen
     * goes off while the carrier's menu waits for the client's reply, and an off screen shows no dialog to read.
     */
    private fun dump(): String =
        runCatching { sh("input keyevent KEYCODE_WAKEUP; uiautomator dump $tmp >/dev/null 2>&1; cat $tmp; rm -f $tmp") }.getOrDefault("")

    /** [dump] until [ok] holds (the screen may still be waking and drawing the dialog again): at most [tries] reads. */
    private fun dumpUntil(tries: Int = 8, ok: (String) -> Boolean): String {
        var xml = ""
        repeat(tries) { i ->
            xml = dump()
            if (ok(xml)) return xml
            if (i < tries - 1) Thread.sleep(400)
        }
        return xml
    }
    private fun tap(p: Pair<Int, Int>) { sh("input tap ${p.first} ${p.second}") }

    /** `{ok, text?, err?, session?}` like [Ussd.send]; `session` true: a menu waits for [reply]. */
    @android.annotation.SuppressLint("MissingPermission")
    fun dial(code: String, sub: Int?): JSONObject {
        if (!UssdCode.valid(code)) return JSONObject().put("ok", false).put("err", "Not a carrier code (like *123#)")
        return try {
            // Dialogs left from before (an answer nobody closed, a menu that timed out) would be read as this answer:
            // closed first, all of them, but only when the window list says one is open (it costs no screen dump).
            repeat(3) { if (UssdScreen.openPhoneDialogs(sh("dumpsys window windows")) > 0) closeOpenDialog() }
            val extras = android.os.Bundle()
            app.sims.accountFor(sub)?.let { extras.putParcelable(android.telecom.TelecomManager.EXTRA_PHONE_ACCOUNT_HANDLE, it) }
            app.getSystemService(android.telecom.TelecomManager::class.java)
                .placeCall(android.net.Uri.fromParts("tel", code, null), extras)
            await(null)
        } catch (t: Throwable) {
            JSONObject().put("ok", false).put("err", t.message ?: t.javaClass.simpleName)
        }
    }

    /** Types [text] into the open menu and presses Send; the next answer as from [dial]. */
    fun reply(text: String): JSONObject {
        if (!UssdScreen.validReply(text)) return JSONObject().put("ok", false).put("err", "A reply is digits, * or #")
        return try {
            // The screen went off since the menu came (a locked phone): woken, the menu shows again in a moment.
            val xml = dumpUntil { UssdScreen.centre(it, null) != null }
            val field = UssdScreen.centre(xml, null) ?: return JSONObject().put("ok", false).put("err", "No carrier menu is open (it may have timed out)")
            val before = UssdScreen.text(xml)
            tap(field)
            sh("input text '$text'")
            UssdScreen.centre(dump(), "button1")?.let(::tap) ?: sh("input keyevent KEYCODE_ENTER")
            await(before, text)
        } catch (t: Throwable) {
            JSONObject().put("ok", false).put("err", t.message ?: t.javaClass.simpleName)
        }
    }

    /** Closes an open menu (Cancel, else Back). */
    fun cancel() {
        holdScreen(false)
        runCatching { UssdScreen.centre(dumpUntil(4) { UssdScreen.centre(it, "button2") != null }, "button2")?.let(::tap) ?: sh("input keyevent KEYCODE_BACK") }
    }

    /** A USSD dialog still on the screen (a final answer, an error): closed with OK, else Back. */
    private fun closeOpenDialog() {
        val xml = dump()
        if (UssdScreen.text(xml) == null) return
        UssdScreen.centre(xml, if (UssdScreen.waitsForReply(xml)) "button2" else "button1")?.let(::tap) ?: sh("input keyevent KEYCODE_BACK")
    }

    /**
     * Waits (at most 25 s) for the carrier's next answer ([AnswerWatch]); closes final answers. Reads every 0.3 s (a read
     * itself takes about a second), so the answer reaches the client soon after the Android phone shows it. Without an
     * answer, a dialog still open is closed: nothing would answer or close it later (the client offers no reply then).
     */
    private fun await(previous: String?, typed: String? = null): JSONObject {
        val deadline = android.os.SystemClock.elapsedRealtime() + 25_000
        val watch = AnswerWatch(previous, typed)
        while (android.os.SystemClock.elapsedRealtime() < deadline) {
            Thread.sleep(300)
            val xml = dump()
            val text = watch.see(xml) ?: continue
            if (UssdScreen.waitsForReply(xml)) { holdScreen(true); return JSONObject().put("ok", true).put("text", text).put("session", true) }
            holdScreen(false)
            UssdScreen.centre(xml, "button1")?.let(::tap) ?: sh("input keyevent KEYCODE_BACK")
            return JSONObject().put("ok", true).put("text", text)
        }
        holdScreen(false)
        if (watch.last.isNotEmpty()) return JSONObject().put("ok", true).put("text", watch.last)
        runCatching { closeOpenDialog() }
        return JSONObject().put("ok", false).put("err", "The carrier did not answer in 25 seconds")
    }

    companion object {
        /** How long the screen is held on for one open menu (carrier menus time out sooner). */
        const val MENU_SCREEN_MS = 120_000L
    }
}

/**
 * Says from successive screen dumps when the carrier's next answer shows: a dialog text that reads the same twice in a
 * row. After a code that is any text; after a reply ([previous]: the menu's text, [typed]: the reply in its field) the
 * old dialog must be gone first: its text changed or went, or its field no longer holds the reply. The carrier may
 * answer a choice that is not on the menu with that same menu again, which is then the answer (not "no answer").
 */
class AnswerWatch(private val previous: String?, private val typed: String?) {
    private var redrawn = previous == null

    /** The latest text read once (what is shown when the wait ends without a second read). */
    var last = ""; private set

    fun see(xml: String): String? {
        val text = UssdScreen.text(xml)
        if (!redrawn) {
            if (text == previous && UssdScreen.field(xml) == typed) return null   // still the dialog the reply went into
            redrawn = true
        }
        if (text == null) return null
        // A dialog with its OK / Send button is drawn in full (the "running…" progress dialog has none): no second read,
        // which took another ~3 s every time (owner, 2026-12-01: "very slow").
        if (UssdScreen.centre(xml, "button1") != null) return text
        if (text == last) return text
        last = text
        return null
    }
}
