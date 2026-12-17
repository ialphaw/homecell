package app.tether.report

import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class ProblemLogTest {
    @get:Rule val folder = TemporaryFolder()

    @Test fun repeatedSameProblemWithinHourUpdatesOneEntry() {
        var now = 1_000_000L
        val log = ProblemLog(File(folder.root, "problems.json")) { now }

        val first = log.record("warn", "relay.connect_failed", "connection refused")
        now += 3_599_999L
        val repeated = log.record("error", "relay.connect_failed", "connection refused")

        assertEquals(first.first, repeated.first)
        assertEquals(2, repeated.n)
        assertEquals("error", repeated.sev)
        assertEquals(1, log.all().size)
        assertTrue(repeated.t > first.t)
        now = first.first + 3_600_001L
        log.record("warn", "relay.connect_failed", "connection refused")
        assertEquals(2, log.all().size)
    }

    @Test fun recordScrubsPhoneNumberShapesAndTruncatesMessages() {
        val log = ProblemLog(File(folder.root, "problems.json")) { 1_000L }

        val entry = log.record("warn", "sms.send_failed", "to +98 912 345 6789 failed; fallback 0912-345-6789")
        val long = log.record("warn", "sms.send_failed", "x".repeat(250))

        assertEquals("to # failed; fallback #", entry.msg)
        assertEquals(200, long.msg.length)
    }

    @Test fun capsEntriesAndRemovesEntriesOlderThanThirtyDays() {
        var now = 100_000L
        val file = File(folder.root, "problems.json")
        val log = ProblemLog(file) { now }

        repeat(501) { log.record("warn", "relay.connect_failed", "failure $it") }
        assertEquals(500, log.all().size)
        assertEquals("failure 1", log.all().first().msg)

        now += ProblemLog.MAX_AGE_MS + 2_000
        log.record("warn", "relay.auth", "unauthorized")
        assertEquals(listOf("relay.auth"), log.all().map { it.code })
        assertEquals(listOf("relay.auth"), ProblemLog(file) { now }.all().map { it.code })
    }

    @Test fun pendingUsesTheUploadedWatermarkAndKeepsLaterChanges() {
        var now = 10_000L
        val log = ProblemLog(File(folder.root, "problems.json")) { now }
        val first = log.record("warn", "relay.connect_failed", "offline")

        assertEquals(listOf(first), log.pending(0))
        log.markUploaded(first.t)
        assertTrue(log.pending(0).isEmpty())

        now += 1
        val second = log.record("warn", "relay.auth", "HTTP 401")
        assertEquals(listOf(second), log.pending(0))
        assertEquals(second, ProblemLog(File(folder.root, "problems.json")) { now }.pending(0).single())
    }

    @Test fun uploadBodyStaysUnderEntryAndByteLimits() {
        val entries = (1..250).map { index ->
            ProblemEntry(
                t = index.toLong(), first = index.toLong(), sev = "warn", code = "relay.connect_failed",
                msg = "x".repeat(200), n = 1,
            )
        }

        val payload = ProblemUploadBody.build("Homecell, 1.2.3 (42), Android", 99_000L, entries)
        val body = JSONObject(payload.json)
        val encoded = payload.json.toByteArray(Charsets.UTF_8)

        assertTrue(body.getJSONArray("entries").length() <= ProblemUploadBody.MAX_ENTRIES)
        assertTrue(encoded.size <= ProblemUploadBody.MAX_BYTES)
        assertEquals(body.getJSONArray("entries").length(), payload.entries.size)
        assertFalse(payload.entries.isEmpty())
        assertEquals("Homecell, 1.2.3 (42), Android", body.getString("app"))
        assertEquals(99_000L, body.getLong("sent"))
    }
}
