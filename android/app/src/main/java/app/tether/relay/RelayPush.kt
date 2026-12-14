package app.tether.relay

import org.json.JSONObject

/** Builds Bark notification payloads and their relay wire frames. */
object RelayPush {
    /**
     * The Bark call-ring JSON: says only that a call is ringing (no name, no number), plus the SIM on two-SIM phones.
     * `call=1` is Bark's call mode: the ringtone repeats for about 30 s, even on a locked phone.
     */
    fun ring(simLabel: String?, cid: String): String = JSONObject()
        .put("title", TITLE)
        .put("body", if (simLabel == null) "Incoming call" else "Incoming call · $simLabel")
        .put("level", "timeSensitive")
        .put("sound", "minuet")
        .put("url", "tether://call?cid=${percentEncode(cid)}")
        .put("group", "calls")
        .put("isArchive", "0")
        .put("call", "1")
        .toString()

    /** Creates an unencrypted relay frame that deletes a previously sent call notification. */
    fun deleteFrame(id: String, device: String, nid: String): String = JSONObject()
        .put("t", "push")
        .put("id", id)
        .put("device", device)
        .put("nid", nid)
        .put("delete", true)
        .put("force", true)
        .toString()

    /**
     * The Bark SMS JSON, like an iPhone message alert: the sender (contact name, else number) as the title and the
     * text as the body, cut to [SMS_BODY_MAX] characters. A detected one-time code also goes in `copy`.
     * The relay encrypts the payload with the Bark key, so only the iPhone reads the text.
     */
    fun sms(sender: String, text: String): String {
        val code = oneTimeCode(text)
        val body = text.trim().ifEmpty { "New message" }
        return JSONObject()
            .put("title", sender)
            .put("body", if (body.length > SMS_BODY_MAX) body.take(SMS_BODY_MAX - 1) + "…" else body)
            .put("group", "sms")
            .put("url", MESSAGES_URL)
            .put("level", "timeSensitive")
            .apply { code?.let { put("copy", it) } }
            .toString()
    }

    /** The test push the Relay screens send: its own text under the same title. */
    fun test(body: String): String = JSONObject()
        .put("title", TITLE)
        .put("body", body)
        .put("group", "sms")
        .put("url", MESSAGES_URL)
        .put("level", "timeSensitive")
        .toString()

    /** Returns the first standalone 4–8 digit code as ASCII digits, or null when none is present. */
    fun oneTimeCode(text: String): String? {
        val match = OTP_PATTERN.find(text)?.value ?: return null
        return buildString(match.length) {
            for (digit in match) {
                append(
                    when (digit) {
                        in '۰'..'۹' -> ('0'.code + digit.code - '۰'.code).toChar()
                        in '٠'..'٩' -> ('0'.code + digit.code - '٠'.code).toChar()
                        else -> digit
                    },
                )
            }
        }
    }

    /** Creates a relay push frame with an optional plaintext Bark notification id. */
    fun frame(
        id: String,
        device: String,
        sealed: BarkCrypto.Sealed,
        force: Boolean,
        nid: String? = null,
    ): String = JSONObject()
        .put("t", "push")
        .put("id", id)
        .put("device", device)
        .put("ct", sealed.ct)
        .put("iv", sealed.iv)
        .apply {
            if (nid != null) put("nid", nid)
            if (force) put("force", true)
        }
        .toString()

    private fun percentEncode(value: String): String = buildString {
        for (byte in value.toByteArray(Charsets.UTF_8)) {
            val unsigned = byte.toInt() and 0xff
            if (unsigned in 'a'.code..'z'.code || unsigned in 'A'.code..'Z'.code ||
                unsigned in '0'.code..'9'.code || unsigned == '-'.code || unsigned == '.'.code ||
                unsigned == '_'.code || unsigned == '~'.code
            ) {
                append(unsigned.toChar())
            } else {
                append('%')
                append(HEX[unsigned ushr 4])
                append(HEX[unsigned and 0x0f])
            }
        }
    }

    private const val TITLE = "Cellular"
    private const val MESSAGES_URL = "tether://messages"

    /** Longest SMS text a push carries; the encrypted payload must stay under Apple's 4 KB push limit. */
    const val SMS_BODY_MAX = 500
    private const val HEX = "0123456789ABCDEF"
    private val OTP_PATTERN = Regex(
        "(?<![0-9\\u06F0-\\u06F9\\u0660-\\u0669])[0-9\\u06F0-\\u06F9\\u0660-\\u0669]{4,8}(?![0-9\\u06F0-\\u06F9\\u0660-\\u0669])",
    )
}

internal fun interface RelayCallPushCancellation {
    fun cancel()
}

internal fun interface RelayCallPushScheduler {
    fun schedule(delayMs: Long, task: () -> Unit): RelayCallPushCancellation
}

/** Sends a ringing Bark alert, repeats it once Bark's 30 s call ring runs out, and clears every confirmed alert when the call ends. */
internal class RelayCallPushTracker(
    private val scheduler: RelayCallPushScheduler,
    private val onFailure: (Throwable) -> Unit = { throw it },
) {
    private class CallPush(
        val request: (number: Int, onResult: (Boolean) -> Unit) -> Boolean,
        val clear: (nid: String) -> Unit,
    ) {
        var active = true
        var scheduled: RelayCallPushCancellation? = null
        val pending = mutableSetOf<Int>()
        val sent = mutableSetOf<Int>()
    }

    private val lock = Any()
    private val calls = mutableMapOf<String, CallPush>()

    fun ringing(
        cid: String,
        request: (number: Int, onResult: (Boolean) -> Unit) -> Boolean,
        clear: (nid: String) -> Unit,
    ) {
        val call = synchronized(lock) {
            if (calls.containsKey(cid)) return
            CallPush(request, clear).also { calls[cid] = it }
        }
        scheduleNext(cid, call, 1)
        send(cid, call, 0)
    }

    fun finished(cid: String) {
        val (call, scheduled, sent) = synchronized(lock) {
            val call = calls[cid] ?: return
            if (!call.active) return
            call.active = false
            val scheduled = call.scheduled
            call.scheduled = null
            val sent = call.sent.toList()
            call.sent.clear()
            removeIfDone(cid, call)
            Triple(call, scheduled, sent)
        }
        scheduled?.cancel()
        clear(call, cid, sent)
    }

    private fun scheduleNext(cid: String, call: CallPush, number: Int) {
        val scheduled = scheduler.schedule(REPEAT_INTERVAL_MS) {
            try {
                synchronized(lock) {
                    if (!call.active || calls[cid] !== call) return@schedule
                    call.scheduled = null
                }
                if (number < MAX_PUSHES - 1) scheduleNext(cid, call, number + 1)
                send(cid, call, number)
            } catch (failure: Throwable) {
                onFailure(failure)
            }
        }
        val cancel = synchronized(lock) {
            if (call.active && calls[cid] === call) {
                call.scheduled = scheduled
                false
            } else {
                true
            }
        }
        if (cancel) scheduled.cancel()
    }

    private fun send(cid: String, call: CallPush, number: Int) {
        val shouldSend = synchronized(lock) {
            call.active && calls[cid] === call && call.pending.add(number)
        }
        if (!shouldSend) return

        val accepted = try {
            call.request(number) { wasSent ->
                val clearNow = synchronized(lock) {
                    if (!call.pending.remove(number)) return@synchronized false
                    if (!wasSent) {
                        removeIfDone(cid, call)
                        return@synchronized false
                    }
                    if (call.active && calls[cid] === call) {
                        call.sent.add(number)
                        false
                    } else {
                        removeIfDone(cid, call)
                        true
                    }
                }
                if (clearNow) clear(call, cid, listOf(number))
            }
        } catch (failure: Throwable) {
            synchronized(lock) {
                call.pending.remove(number)
                removeIfDone(cid, call)
            }
            onFailure(failure)
            return
        }
        if (!accepted) synchronized(lock) {
            call.pending.remove(number)
            removeIfDone(cid, call)
        }
    }

    private fun clear(call: CallPush, cid: String, numbers: List<Int>) {
        numbers.forEach { number ->
            try {
                call.clear(notificationId(cid, number))
            } catch (failure: Throwable) {
                onFailure(failure)
            }
        }
    }

    private fun removeIfDone(cid: String, call: CallPush) {
        if (!call.active && call.pending.isEmpty() && calls[cid] === call) calls.remove(cid)
    }

    internal companion object {
        const val MAX_PUSHES = 2
        const val REPEAT_INTERVAL_MS = 30_000L

        fun notificationId(cid: String, number: Int): String = "call-$cid-$number"
    }
}
