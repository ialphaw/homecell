package app.tether.relay

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RelayPushTest {
    @Test fun buildsIncomingCallRingPayload() {
        val ring = JSONObject(RelayPush.ring("Sara", null))
        assertEquals(
            setOf("title", "body", "call", "level", "sound", "url", "group", "isArchive"),
            ring.keys().asSequence().toSet(),
        )
        assertEquals("Sara", ring.getString("title"))
        assertEquals("Incoming call", ring.getString("body"))
        assertEquals("1", ring.getString("call"))
        assertEquals("timeSensitive", ring.getString("level"))
        assertEquals("minuet", ring.getString("sound"))
        assertEquals("tether://open", ring.getString("url"))
        assertEquals("calls", ring.getString("group"))
        assertFalse(ring.has("id"))
        assertEquals("0", ring.getString("isArchive"))

        assertEquals("Incoming call · SIM 2", JSONObject(RelayPush.ring("Sara", "SIM 2")).getString("body"))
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

    @Test fun includesSmsCodeAndTruncatesLongBodies() {
        val withCode = JSONObject(RelayPush.sms("Bank", "Your code is 482913. Do not share"))
        assertEquals("482913", withCode.getString("copy"))
        assertEquals("sms", withCode.getString("group"))

        val longSms = JSONObject(RelayPush.sms("Ali", "x".repeat(200)))
        assertEquals(120, longSms.getString("body").length)
        assertFalse(longSms.has("copy"))
    }

    @Test fun extractsOnlyFourToEightDigitCodesAcrossSupportedScripts() {
        assertEquals("482913", RelayPush.oneTimeCode("کد شما ۴۸۲۹۱۳ است"))
        assertNull(RelayPush.oneTimeCode("call 09121234567"))
        assertNull(RelayPush.oneTimeCode("pin 123"))
        assertEquals("0123", RelayPush.oneTimeCode("٠١٢٣"))
    }

    @Test fun clearsOnlyCallNotificationsWhoseRingWasReportedSent() {
        val calls = RelayCallPushTracker()
        val cleared = mutableListOf<String>()
        val reports = mutableListOf<(Boolean) -> Unit>()

        calls.ringing("7", { report -> reports += report; true }) { cleared += it }
        reports[0](false)
        calls.finished("7") { cleared += it }
        assertTrue(cleared.isEmpty())

        calls.ringing("8", { report -> reports += report; true }) { cleared += it }
        calls.finished("8") { cleared += it }
        reports[1](true)

        calls.ringing("9", { report -> reports += report; true }) { cleared += it }
        reports[2](true)
        calls.finished("9") { cleared += it }

        assertEquals(listOf("call-8", "call-9"), cleared)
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
