package app.tether.relay

import java.util.Base64
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RelayConfigTest {
    @Test fun generatedRoomAndSecretsHaveRelayLengthsAndEncoding() {
        val config = RelayConfig.generate("https://bridge.ialphaw.online")
        val base64Url = Regex("^[A-Za-z0-9_-]+$")

        assertEquals(22, config.room.length)
        assertEquals(43, config.phoneSecret.length)
        assertEquals(43, config.clientSecret.length)
        assertTrue(base64Url.matches(config.room))
        assertTrue(base64Url.matches(config.phoneSecret))
        assertTrue(base64Url.matches(config.clientSecret))
        assertNotEquals(config.phoneSecret, config.clientSecret)
    }

    @Test fun derivesWebSocketAndRoomsUrlsWithoutTrailingSlash() {
        val config = RelayConfig("https://bridge.ialphaw.online/", "r".repeat(22), "p".repeat(43), "c".repeat(43))

        assertEquals("https://bridge.ialphaw.online", config.endpoint())
        assertNull(config.certPin())
        assertEquals(
            "wss://bridge.ialphaw.online/v1/rooms/rrrrrrrrrrrrrrrrrrrrrr/ws?role=phone",
            config.wsUrl(),
        )
        assertEquals("https://bridge.ialphaw.online/v1/rooms", config.roomsUrl())
    }

    @Test fun mapsLocalHttpToWebSocket() {
        val config = RelayConfig("http://127.0.0.1:8787", "r".repeat(22), "p".repeat(43), "c".repeat(43))

        assertTrue(config.wsUrl().startsWith("ws://127.0.0.1:8787/v1/rooms/"))
    }
    @Test fun pinnedBaseUrlKeepsPinForPairingButOmitsItFromRequests() {
        val pin = "A".repeat(43)
        val room = "r".repeat(22)
        val secret = "c".repeat(43)
        val config = RelayConfig("https://relay.example///#sha256=$pin", room, "p".repeat(43), secret)

        assertEquals("https://relay.example", config.endpoint())
        assertEquals(pin, config.certPin())
        assertEquals("wss://relay.example/v1/rooms/$room/ws?role=phone", config.wsUrl())
        assertNull(RelayConfig("https://relay.example#sha256=invalid", room, "p".repeat(43), secret).certPin())
        assertEquals("https://relay.example/v1/rooms", config.roomsUrl())
        assertEquals(
            "https://relay.example#sha256=$pin|$room|$secret",
            String(Base64.getUrlDecoder().decode(config.pairParam()), Charsets.UTF_8),
        )
    }


    @Test fun pairParamEncodesNormalizedBaseUrlRoomAndClientSecret() {
        val config = RelayConfig("https://bridge.ialphaw.online/", "r".repeat(22), "p".repeat(43), "c".repeat(43))
        val pairParam = config.pairParam()

        assertEquals(
            "https://bridge.ialphaw.online|${"r".repeat(22)}|${"c".repeat(43)}",
            String(Base64.getUrlDecoder().decode(pairParam), Charsets.UTF_8),
        )
        assertTrue(!pairParam.contains('='))
    }

    @Test fun toStringDoesNotExposeSecrets() { val config = RelayConfig("https://relay.example", "room", "phone-secret", "client-secret"); assertFalse(config.toString().contains(config.phoneSecret) || config.toString().contains(config.clientSecret)) }

    @Test fun hashesUtf8TextAsLowercaseSha256Hex() {
        assertEquals("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", RelayConfig.sha256Hex("abc"))
    }
}
