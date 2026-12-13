package app.tether.audio

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.PI
import kotlin.math.sin

class CodecsTest {
    @Test fun opusRecoversAFrameFromTheFollowingVoicedPacket() {
        val input = ShortArray(320 * 10) { i ->
            (12_000 * sin(2.0 * PI * 300.0 * i / 16_000.0)).toInt().toShort()
        }
        val packets = OpusCodec().encode(input)
        assertEquals(10, packets.size)

        val decoder = OpusCodec()
        assertEquals(320, decoder.decode(packets[0])!!.size)
        val recovered = decoder.recover(packets[1])

        assertNotNull(recovered)
        assertEquals(320, recovered!!.size)
        val energy = recovered.sumOf { it.toLong() * it }
        assertTrue("FEC output should contain voiced energy: $energy", energy > 320L * 100L)
    }

    @Test fun pcmuHasNoInbandFecRecovery() {
        assertNull(PcmuCodec().recover(ByteArray(160)))
    }
}
