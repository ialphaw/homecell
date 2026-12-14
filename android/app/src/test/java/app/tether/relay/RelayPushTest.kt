package app.tether.relay

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RelayPushTest {
    @Test fun callRingUsesCallModeAndDeepLinkWithoutCallerIdentity() {
        val cid = "call/+ 7"
        val ring = JSONObject(RelayPush.ring(null, cid))
        assertEquals("Cellular", ring.getString("title"))
        assertEquals("Incoming call", ring.getString("body"))
        assertEquals("timeSensitive", ring.getString("level"))
        assertEquals("minuet", ring.getString("sound"))
        assertEquals("calls", ring.getString("group"))
        assertEquals("0", ring.getString("isArchive"))
        assertEquals("tether://call?cid=call%2F%2B%207", ring.getString("url"))
        assertEquals("1", ring.getString("call"))
        assertFalse(ring.toString().contains("+98"))
        assertEquals("Incoming call · SIM 2", JSONObject(RelayPush.ring("SIM 2", cid)).getString("body"))
    }


    @Test fun buildsPlaintextNotificationIdFrame() {
        val sealed = BarkCrypto.Sealed("Y3Q=", "abcdefghijklmnop")
        val frame = JSONObject(RelayPush.frame("frame-1", "dev", sealed, false, nid = "call-7"))

        assertEquals("call-7", frame.getString("nid"))
        assertEquals("Y3Q=", frame.getString("ct"))
        assertEquals("abcdefghijklmnop", frame.getString("iv"))
        assertFalse(frame.has("delete"))
    }

    @Test fun buildsUnencryptedForcedCallDeleteFrame() {
        val frame = JSONObject(RelayPush.deleteFrame("frame-2", "dev", "call-7"))

        assertEquals(
            setOf("t", "id", "device", "nid", "delete", "force"),
            frame.keys().asSequence().toSet(),
        )
        assertEquals("push", frame.getString("t"))
        assertEquals("frame-2", frame.getString("id"))
        assertEquals("dev", frame.getString("device"))
        assertEquals("call-7", frame.getString("nid"))
        assertTrue(frame.getBoolean("delete"))
        assertTrue(frame.getBoolean("force"))
    }

    @Test fun smsShowsSenderAndTextLikeAMessageAlert() {
        val withCode = JSONObject(RelayPush.sms("Bank Mellat", "Your code is 482913. Do not share"))
        assertEquals("Bank Mellat", withCode.getString("title"))
        assertEquals("Your code is 482913. Do not share", withCode.getString("body"))
        assertEquals("482913", withCode.getString("copy"))
        assertEquals("sms", withCode.getString("group"))
        assertEquals("tether://messages", withCode.getString("url"))

        val plain = JSONObject(RelayPush.sms("+989121234567", "salam, kojaii?"))
        assertEquals("+989121234567", plain.getString("title"))
        assertEquals("salam, kojaii?", plain.getString("body"))
        assertFalse(plain.has("copy"))
    }

    @Test fun smsBodyIsCutToTheLimit() {
        val long = JSONObject(RelayPush.sms("A", "x".repeat(RelayPush.SMS_BODY_MAX + 50))).getString("body")
        assertEquals(RelayPush.SMS_BODY_MAX, long.length)
        assertTrue(long.endsWith("…"))
        assertEquals("New message", JSONObject(RelayPush.sms("A", "  ")).getString("body"))
    }

    @Test fun testPushKeepsItsBodyUnderTheCellularTitle() {
        val t = JSONObject(RelayPush.test("Test from A52"))
        assertEquals("Cellular", t.getString("title"))
        assertEquals("Test from A52", t.getString("body"))
        assertEquals("sms", t.getString("group"))
        assertEquals("tether://messages", t.getString("url"))
    }

    @Test fun extractsOnlyFourToEightDigitCodesAcrossSupportedScripts() {
        assertEquals("482913", RelayPush.oneTimeCode("کد شما ۴۸۲۹۱۳ است"))
        assertNull(RelayPush.oneTimeCode("call 09121234567"))
        assertNull(RelayPush.oneTimeCode("pin 123"))
        assertEquals("0123", RelayPush.oneTimeCode("٠١٢٣"))
    }

    @Test fun repeatsTheCallRingWhenBarksRingRunsOutWithDistinctIds() {
        val scheduler = FakeRelayCallPushScheduler()
        val calls = RelayCallPushTracker(scheduler)
        val times = mutableListOf<Long>()
        val nids = mutableListOf<String>()

        calls.ringing("7", { number, report ->
            times += scheduler.now
            nids += RelayCallPushTracker.notificationId("7", number)
            report(true)
            true
        }) {}

        repeat(RelayCallPushTracker.MAX_PUSHES - 1) { scheduler.advanceBy(RelayCallPushTracker.REPEAT_INTERVAL_MS) }
        scheduler.advanceBy(30_000)

        assertEquals((0 until RelayCallPushTracker.MAX_PUSHES).map { it * RelayCallPushTracker.REPEAT_INTERVAL_MS }, times)
        assertEquals((0 until RelayCallPushTracker.MAX_PUSHES).map { RelayCallPushTracker.notificationId("7", it) }, nids)
        assertEquals(RelayCallPushTracker.MAX_PUSHES, nids.distinct().size)
    }

    @Test fun endingAfterTwoPushesStopsRepeatsAndDeletesBothConfirmedNotifications() {
        val scheduler = FakeRelayCallPushScheduler()
        val calls = RelayCallPushTracker(scheduler)
        val sent = mutableListOf<String>()
        val cleared = mutableListOf<String>()

        calls.ringing("8", { number, report ->
            sent += RelayCallPushTracker.notificationId("8", number)
            report(true)
            true
        }) { cleared += it }
        scheduler.advanceBy(RelayCallPushTracker.REPEAT_INTERVAL_MS)
        calls.finished("8")
        scheduler.advanceBy(30_000)

        assertEquals(listOf("call-8-0", "call-8-1"), sent)
        assertEquals(sent, cleared)
    }

    @Test fun deletesPushConfirmedAfterCallFinished() {
        val scheduler = FakeRelayCallPushScheduler()
        val calls = RelayCallPushTracker(scheduler)
        val cleared = mutableListOf<String>()
        var report: ((Boolean) -> Unit)? = null

        calls.ringing("9", { number, onResult ->
            report = onResult
            true
        }) { cleared += it }
        calls.finished("9")
        assertTrue(cleared.isEmpty())

        report!!(true)
        assertEquals(listOf("call-9-0"), cleared)
    }

    @Test fun addsForceOnlyWhenRequestedInPushFrame() {
        val sealed = BarkCrypto.Sealed("Y3Q=", "abcdefghijklmnop")

        val ordinary = JSONObject(RelayPush.frame("frame-1", "dev", sealed, false))
        assertFalse(ordinary.has("nid"))
        assertFalse(ordinary.has("force"))
        assertEquals("push", ordinary.getString("t"))
        assertEquals("frame-1", ordinary.getString("id"))
        assertEquals("dev", ordinary.getString("device"))
        assertEquals("Y3Q=", ordinary.getString("ct"))
        assertEquals("abcdefghijklmnop", ordinary.getString("iv"))

        assertTrue(JSONObject(RelayPush.frame("frame-2", "dev", sealed, true)).getBoolean("force"))
    }
}

private class FakeRelayCallPushScheduler : RelayCallPushScheduler {
    private class Cancellation : RelayCallPushCancellation {
        var cancelled = false
        override fun cancel() { cancelled = true }
    }

    private data class Entry(
        val at: Long,
        val order: Int,
        val task: () -> Unit,
        val cancellation: Cancellation,
    )

    private val entries = mutableListOf<Entry>()
    private var order = 0
    var now = 0L
        private set

    override fun schedule(delayMs: Long, task: () -> Unit): RelayCallPushCancellation {
        val cancellation = Cancellation()
        entries += Entry(now + delayMs, order++, task, cancellation)
        return cancellation
    }

    fun advanceBy(deltaMs: Long) {
        val target = now + deltaMs
        while (true) {
            val next = entries
                .filter { !it.cancellation.cancelled && it.at <= target }
                .minWithOrNull(compareBy<Entry> { it.at }.thenBy { it.order })
                ?: break
            entries.remove(next)
            now = next.at
            if (!next.cancellation.cancelled) next.task()
        }
        entries.removeAll { it.cancellation.cancelled }
        now = target
    }
}
