package app.tether.relay

import org.json.JSONObject
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test

class RouteTestResponderTest {
    @Test fun echoFramesReturnTheSameSignalObjectAndOtherSignalsAreIgnored() {
        val echo = JSONObject("""{"t":"sig","k":"echo","seq":7,"ts":1234,"pad":"xxxxxxxx"}""")

        assertSame(echo, RouteTestResponder.echoResponse(echo))
        assertNull(RouteTestResponder.echoResponse(JSONObject("""{"t":"sig","k":"offer","id":"test_1"}""")))
    }
}
