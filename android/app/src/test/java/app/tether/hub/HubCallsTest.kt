package app.tether.hub

import android.telecom.Call
import android.telecom.TelecomManager
import app.tether.core.T
import app.tether.telecom.CallRegistry
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import app.tether.screens.ScreenRunner
import org.robolectric.Shadows.shadowOf

/**
 * The A54 hub end to end, calls: call.state / call.list to the clients, and call.answer / reject / end / hold / dtmf /
 * dial from them, as far as Telecom: calls are made the way Telecom hands them to the phone app, and what the app asks
 * Telecom to do is recorded ([Phone.telecomAsked]). Call audio needs the helper and is covered on the phone
 * (tools/device-test.sh).
 */
@RunWith(ScreenRunner::class)
class HubCallsTest {
    private val app get() = Phone.app

    @Before fun setUp() { Phone.reset(); Phone.hubHearsCalls() }
    @After fun tearDown() = Phone.tearDown()

    private fun callbacks(call: Call): List<Call.Callback> =
        org.robolectric.util.ReflectionHelpers.getField<List<Any>>(call, "mCallbackRecords")
            .map { org.robolectric.util.ReflectionHelpers.callInstanceMethod(it, "getCallback") }

    private fun cid(c: FakeClient) = c.await(T.CALL_STATE).b.getString("cid")

    @Test fun aRingingCallReachesEveryClientAndIsInTheCallListOfALateOne() {
        val a = FakeClient(app).connect(name = "Test A")
        Phone.ring("+10000000001")
        val st = a.await(T.CALL_STATE)
        assertEquals("ringing", st.b.getString("state")); assertEquals("in", st.b.getString("dir"))
        assertEquals("+10000000001", st.b.getString("num")); assertTrue(st.b.getBoolean("hold"))
        assertFalse(st.b.has("elsewhere"))
        val late = FakeClient(app).connect()
        val list = late.got.first { it.t == T.CALL_LIST }.b.getJSONArray("calls")
        assertEquals(1, list.length()); assertEquals(st.b.getString("cid"), list.getJSONObject(0).getString("cid"))
    }

    @Test fun answerRejectEndHoldAndDtmfReachTelecom() {
        val c = FakeClient(app).connect(name = "Test A")
        val call = Phone.ring("+10000000001")
        val id = cid(c)
        c.send(T.CALL_ANSWER, JSONObject().put("cid", id), id = null)
        waitFor { Phone.telecomAsked.firstOrNull { it.startsWith("answerCall") } }
        Phone.setState(call, Call.STATE_ACTIVE, "+10000000001")
        Phone.telecomAsked.clear()
        c.send(T.CALL_HOLD, JSONObject().put("cid", id).put("on", true), id = null)
        c.send(T.CALL_HOLD, JSONObject().put("cid", id).put("on", false), id = null)
        c.send(T.CALL_DTMF, JSONObject().put("cid", id).put("d", "5"), id = null)
        c.send(T.CALL_DTMF, JSONObject().put("cid", id).put("d", "x"), id = null)   // not a key: ignored
        c.send(T.CALL_END, JSONObject().put("cid", id), id = null)
        val asked = Phone.telecomAsked.map { it.substringBefore('(') }
        assertEquals(listOf("holdCall", "unholdCall", "playDtmfTone", "disconnectCall"), asked)
        assertTrue(Phone.telecomAsked[2].contains("5"))
    }

    @Test fun endingActiveCallThenAnsweringWaitingCallWaitsForDisconnect() {
        val c = FakeClient(app).connect()
        val active = Phone.ring("+10000000001", state = Call.STATE_ACTIVE)
        val waiting = Phone.ring("+10000000002")
        val activeId = CallRegistry.cidOf(active)
        val waitingId = CallRegistry.cidOf(waiting)
        Phone.telecomAsked.clear()

        c.send(T.CALL_END, JSONObject().put("cid", activeId), id = null)
        c.send(T.CALL_ANSWER, JSONObject().put("cid", waitingId), id = null)

        assertEquals(listOf("disconnectCall"), Phone.telecomAsked.map { it.substringBefore('(') })
        Phone.changed(active, Call.STATE_DISCONNECTED)
        callbacks(active).forEach { it.onStateChanged(active, Call.STATE_DISCONNECTED) }
        Phone.idle()
        waitFor { Phone.telecomAsked.any { it.startsWith("answerCall") } }
        assertEquals(listOf("disconnectCall", "answerCall"), Phone.telecomAsked.map { it.substringBefore('(') })
    }

    @Test fun rejectingARingingCallRejectsItAndEndingARingingCallToo() {
        val c = FakeClient(app).connect()
        Phone.ring("+10000000001")
        c.send(T.CALL_REJECT, JSONObject().put("cid", cid(c)), id = null)
        assertEquals(listOf("rejectCall"), Phone.telecomAsked.map { it.substringBefore('(') })
        Phone.telecomAsked.clear()
        // A client that still shows ringing sends call.end: a ringing call is rejected, not left ringing.
        c.send(T.CALL_END, JSONObject().put("cid", c.await(T.CALL_STATE).b.getString("cid")), id = null)
        assertEquals(listOf("rejectCall"), Phone.telecomAsked.map { it.substringBefore('(') })
    }

    @Test fun anUnknownCallIdEndsTheOnlyCallButNeverAnswersAGuess() {
        val c = FakeClient(app).connect()
        val call = Phone.ring("+10000000001")
        c.send(T.CALL_ANSWER, JSONObject().put("cid", "stale"), id = null)
        Thread.sleep(100)
        assertTrue(Phone.telecomAsked.isEmpty())
        Phone.setState(call, Call.STATE_ACTIVE, "+10000000001")
        c.send(T.CALL_END, JSONObject().put("cid", "stale"), id = null)
        assertEquals(listOf("disconnectCall"), Phone.telecomAsked.map { it.substringBefore('(') })
    }

    @Test fun theEndOfACallIsSentOnce() {
        val c = FakeClient(app).connect()
        val call = Phone.ring("+10000000001")
        cid(c)
        c.clear()
        Phone.setState(call, Call.STATE_DISCONNECTED, "+10000000001")
        Phone.endCalls()
        Phone.idle()
        c.await(T.CALL_STATE) { it.b.getString("state") == "ended" }
        Thread.sleep(200)
        assertEquals(1, c.all(T.CALL_STATE).count { it.b.getString("state") == "ended" })
    }

    @Test fun aCallAnsweredOnOneClientShowsElsewhereOnTheOther() {
        val a = FakeClient(app).connect(name = "Test A"); val b = FakeClient(app).connect(name = "Test B")
        val call = Phone.ring("+10000000001")
        val id = cid(a); cid(b)
        a.send(T.CALL_ANSWER, JSONObject().put("cid", id), id = null)
        Thread.sleep(100)
        a.clear(); b.clear()
        Phone.changed(call, Call.STATE_ACTIVE)
        val onB = b.await(T.CALL_STATE) { it.b.getString("state") == "active" }
        assertTrue(onB.b.toString(), onB.b.optBoolean("elsewhere")); assertEquals("Test A", onB.b.getString("where"))
        assertFalse(a.await(T.CALL_STATE) { it.b.getString("state") == "active" }.b.optBoolean("elsewhere"))
    }

    @Test fun dialPlacesTheCallThroughTelecomAndAnswersCallDialed() {
        val c = FakeClient(app).connect()
        val r = c.ask(T.CALL_DIAL, JSONObject().put("num", "+1 000 000 0001"), T.CALL_DIALED)
        assertTrue(r.b.getBoolean("ok"))
        val placed = shadowOf(app.getSystemService(TelecomManager::class.java)).lastOutgoingCall
        assertEquals("+10000000001", placed.address.schemeSpecificPart)
        val empty = c.ask(T.CALL_DIAL, JSONObject().put("num", "abc"), T.CALL_DIALED)
        assertFalse(empty.b.getBoolean("ok")); assertEquals("empty number", empty.b.getString("err"))
    }

    // ------------------------------------------------------------------ test clients and the test line (safety)

    @Test fun aTestClientNeverAnswersEndsOrHoldsARealCall() {
        val t = FakeClient(app, dry = true).connect()
        Phone.ring("+10000000001")
        val id = cid(t)
        for (type in listOf(T.CALL_ANSWER, T.CALL_REJECT, T.CALL_END, T.CALL_HOLD, T.CALL_DTMF, T.CALL_TAKE))
            t.send(type, JSONObject().put("cid", id).put("on", true).put("d", "1"), id = null)
        Thread.sleep(200)
        assertTrue("Telecom was asked ${Phone.telecomAsked}", Phone.telecomAsked.isEmpty())
        assertNull("a test client never takes a real call's audio", app.hub.audio.owner)
    }

    @Test fun aTestClientMayAnswerACallOnTheTestLine() {
        val t = FakeClient(app, dry = true).connect()
        Phone.ring("+10000000009", testLine = true)
        t.send(T.CALL_ANSWER, JSONObject().put("cid", cid(t)), id = null)
        waitFor { Phone.telecomAsked.firstOrNull { it.startsWith("answerCall") } }
    }

    @Test fun aTestClientsDialIsNeverPlaced() {
        val t = FakeClient(app, dry = true).connect()
        assertTrue(t.ask(T.CALL_DIAL, JSONObject().put("num", "+10000000001"), T.CALL_DIALED).b.getBoolean("ok"))
        assertTrue(shadowOf(app.getSystemService(TelecomManager::class.java)).allOutgoingCalls.isEmpty())
    }

    @Test fun theTestFilterKeepsTestCallsFromRealClientsButNeverARealCall() {
        val c = FakeClient(app).connect()
        app.hub.onlyKind = "none"
        try {
            Phone.ring("+10000000009", testLine = true)
            assertTrue("a test-line call is not shown to the real client", c.none(T.CALL_STATE))
            Phone.ring("+10000000001")
            assertEquals("+10000000001", c.await(T.CALL_STATE).b.getString("num"))
        } finally { app.hub.onlyKind = null }
    }
}
