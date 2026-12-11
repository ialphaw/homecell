package app.tether.relay

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class BarkCryptoTest {
    @Test fun sealsJsonWithTheAuthoritativeAes256CbcVector() {
        val sealed = BarkCrypto.seal(
            "{\"body\":\"test\",\"group\":\"sms\"}",
            "12345678901234567890123456789012",
            "abcdefghijklmnop",
        )

        assertEquals("w3dbtUgshQLqMnw8rPzdxLODnRSTtJWqYAiDdMBp1wA=", sealed.ct)
        assertEquals("abcdefghijklmnop", sealed.iv)
    }

    @Test fun generatesAlphanumericIvAndKey() {
        val iv = BarkCrypto.randomIv()
        val key = BarkCrypto.newKey()

        assertTrue(Regex("^[A-Za-z0-9]{16}$").matches(iv))
        assertTrue(Regex("^[A-Za-z0-9]{32}$").matches(key))
        assertNotEquals(BarkCrypto.randomIv(), BarkCrypto.randomIv())
        assertNotEquals(BarkCrypto.newKey(), BarkCrypto.newKey())
    }

    @Test fun rejectsAKeyThatIsNotExactly32Characters() {
        assertThrows(IllegalArgumentException::class.java) {
            BarkCrypto.seal("{}", "k".repeat(31), "abcdefghijklmnop")
        }
    }
}
