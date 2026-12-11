package app.tether.relay

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RelayPushTest {
    @Test fun buildsIncomingCallRingPayload() {
        val ring = JSONObject(RelayPush.ring("7", "Sara", null))
        assertEquals(
            setOf("title", "body", "call", "level", "sound", "url", "group", "id", "isArchive"),
            ring.keys().asSequence().toSet(),
        )
        assertEquals("Sara", ring.getString("title"))
        assertEquals("Incoming call", ring.getString("body"))
        assertEquals("1", ring.getString("call"))
        assertEquals("timeSensitive", ring.getString("level"))
        assertEquals("minuet", ring.getString("sound"))
        assertEquals("tether://open", ring.getString("url"))
        assertEquals("calls", ring.getString("group"))
        assertEquals("call-7", ring.getString("id"))
        assertEquals("0", ring.getString("isArchive"))

        assertEquals("Incoming call · SIM 2", JSONObject(RelayPush.ring("7", "Sara", "SIM 2")).getString("body"))
    }

    @Test fun buildsCallClearPayloadWithOnlyIdAndDelete() {
        val clear = JSONObject(RelayPush.clear("7"))

        assertEquals(setOf("id", "delete"), clear.keys().asSequence().toSet())
        assertEquals("call-7", clear.getString("id"))
        assertEquals("1", clear.getString("delete"))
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

    @Test fun addsForceOnlyWhenRequestedInPushFrame() {
        val sealed = BarkCrypto.Sealed("Y3Q=", "abcdefghijklmnop")

        val ordinary = JSONObject(RelayPush.frame("frame-1", "dev", sealed, false))
        assertFalse(ordinary.has("force"))
        assertEquals("push", ordinary.getString("t"))
        assertEquals("frame-1", ordinary.getString("id"))
        assertEquals("dev", ordinary.getString("device"))
        assertEquals("Y3Q=", ordinary.getString("ct"))
        assertEquals("abcdefghijklmnop", ordinary.getString("iv"))

        assertTrue(JSONObject(RelayPush.frame("frame-2", "dev", sealed, true)).getBoolean("force"))
    }
}
