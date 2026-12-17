package app.tether.link

import android.os.SystemClock
import android.util.Log
import app.tether.core.FramingException
import app.tether.core.HandshakeException
import app.tether.core.Kind
import app.tether.core.Message
import app.tether.core.PeripheralHandshake
import app.tether.core.Proto
import app.tether.core.Record
import app.tether.core.RecordReader
import app.tether.core.RtcAudioCipher
import app.tether.core.SecureSession
import app.tether.core.SessionException
import java.util.concurrent.LinkedBlockingDeque
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

interface ConnectionListener {
    /** False while another (test) session holds the link exclusively: the peer is told to retry. */
    fun admits(c: Connection): Boolean = true
    fun onEstablished(c: Connection, newlyPaired: Boolean)
    fun onMessage(c: Connection, m: Message)
    fun onAudio(c: Connection, payload: ByteArray)
    fun onClosed(c: Connection)
    /**
     * A live session on a packet transport dropped a record or found records missing (protocol §4): a request from the
     * client in it (call.answer, call.end…) may be lost. Called on the link's reader with the connection locked: only
     * schedule work here.
     */
    fun onRecordsLost(c: Connection) {}
}

/** One link to the iPhone: handshake, then sealed records in both directions. */
class Connection(val transport: Transport, private val keys: Keys, private val listener: ConnectionListener) {
    private enum class State { HELLO, FINISH, UP, CLOSED }

    private val reader = RecordReader()
    @Volatile private var state = State.HELLO
    private var handshake: PeripheralHandshake? = null
    private var pendingStatic: ByteArray? = null
    private var pairing = false
    @Volatile var session: SecureSession? = null; private set
    @Volatile var audioSidePath: ((ByteArray) -> Boolean)? = null
    private var rtcCipherSession: SecureSession? = null
    private var rtcCipherValue: RtcAudioCipher? = null
    private val relayAudioTxCount = AtomicLong()
    private val relayAudioRxCount = AtomicLong()
    @Volatile private var relayAudioDroppedAtStart = transport.audioDroppedForBacklog
    val relayAudioTx: Long get() = relayAudioTxCount.get()
    val relayAudioRx: Long get() = relayAudioRxCount.get()
    val relayAudioDroppedBacklog: Long get() = maxOf(0L, transport.audioDroppedForBacklog - relayAudioDroppedAtStart)

    /** Returns the RTC cipher shared by every PeerConnection in this link session. */
    fun rtcAudioCipher(): RtcAudioCipher? = synchronized(this) {
        val current = session
        if (current == null) {
            rtcCipherSession = null
            rtcCipherValue = null
            null
        } else {
            if (rtcCipherSession !== current) {
                rtcCipherSession = current
                rtcCipherValue = current.rtcAudioCipher()
            }
            rtcCipherValue
        }
    }

    fun resetAudioPathStats() {
        relayAudioTxCount.set(0)
        relayAudioRxCount.set(0)
        relayAudioDroppedAtStart = transport.audioDroppedForBacklog
    }

    /** Normal lane (sync pages, status…) and priority lane (handshake, call events, audio). */
    private val queue = LinkedBlockingDeque<Item>()
    private val prio = LinkedBlockingDeque<Item>()
    private var bulkPausedUntil = 0L
    @Volatile var lastRx = SystemClock.elapsedRealtime(); private set
    /** When the hub last woke this client for being silent (see LinkPolicy.idle); 0: never. */
    @Volatile var wokeAt = 0L
    /** Since when a record has been half received (0: none). A live stream completes records within milliseconds. */
    @Volatile private var partialSince = 0L
    @Volatile private var upAt = 0L
    /** How long a record has been half received: a lost or corrupted chunk leaves the stream stuck mid-record. */
    fun stalledMs(now: Long = SystemClock.elapsedRealtime()) = partialSince.let { if (it == 0L) 0L else now - it }
    /** The client's static key once the handshake is done: identifies iPhone vs Mac across reconnects. */
    @Volatile var peerKey: ByteArray? = null; private set
    /** From the client's sync: "iphone" / "android" (the Android client), its name, and the codecs it can decode. */
    @Volatile var kind = "iphone"
    @Volatile var name = "iPhone"
    @Volatile var codecs: List<String> = listOf("pcmu")
    /** Last user action (answer, dial, take) from this client, for choosing where call audio goes. */
    @Volatile var lastAction = 0L

    private class Item(val channel: Int, val payload: ByteArray, val audio: Boolean,
                       val raw: Record? = null, val bulk: Boolean = false, val pauseBulkAfter: Boolean = false,
                       val at: Long = SystemClock.elapsedRealtime(),
                       val atNs: Long = System.nanoTime())

    /** Audio records: queue → written delay, and frames dropped late or for overflow (call statistics). */
    val audioDelay = app.tether.audio.QueueDelay()

    val isUp get() = state == State.UP

    fun start() {
        Thread({ android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO); writerLoop() }, "link-tx").start()
        transport.start({ b, n -> onBytes(b, n) }, { close("transport closed") })
        // A peer that never finishes the handshake is dropped.
        Thread({
            Thread.sleep(15_000)
            if (state != State.UP && state != State.CLOSED) close("handshake timeout")
        }, "hs-timeout").start()
    }


    fun send(m: Message, bulk: Boolean = false) {
        if (state != State.UP) return
        val b = fits(m) ?: return
        queue.put(Item(Proto.CH_CONTROL, b, false, bulk = bulk))
    }

    /** A record body holds at most 65534 bytes: an oversized message is dropped with a log line, never sent
     *  (the writer would fail and close the link, and every re-sync would do it again). */
    private fun fits(m: Message): ByteArray? = m.toJson().takeIf { it.size <= 65_000 }
        ?: run { Log.e(TAG, "dropped ${m.t}: over the record limit"); null }

    /** Call events jump ahead of normal messages (a big sync may be queued) but keep their own order:
     *  "ringing" then "ended" must never arrive as "ended" then "ringing". */
    fun sendUrgent(m: Message, pauseBulkAfter: Boolean = false) {
        if (state != State.UP) return
        val b = fits(m) ?: return
        prio.put(Item(Proto.CH_CONTROL, b, false, pauseBulkAfter = pauseBulkAfter && transport.label == "gatt"))
    }

    /** Audio is dropped when the link is backed up (> 60 ms old at send time). */
    fun sendAudio(frame: ByteArray) {
        if (state != State.UP) return
        if (transport.label == "relay") audioSidePath?.invoke(frame)
        // Never let audio pile up: drop the oldest audio frame (it is the stalest), never a call event or record.
        if (prio.size > 25) prio.firstOrNull { it.audio }?.let { if (prio.remove(it)) audioDelay.droppedOverflow() }
        prio.put(Item(Proto.CH_AUDIO, frame, true))
    }

    private fun sendRaw(r: Record) = prio.put(Item(0, ByteArray(0), false, raw = r))

    private fun nextItem(): Item? {
        prio.poll()?.let { return it }
        val next = queue.peek()
        if (next != null && (!next.bulk || SystemClock.elapsedRealtime() >= bulkPausedUntil)) return queue.poll()
        return prio.poll(20, TimeUnit.MILLISECONDS)
    }

    private fun writerLoop() {
        try {
            while (state != State.CLOSED) {
                val it = nextItem() ?: continue
                if (it.raw != null) { transport.write(it.raw.encoded()); noteTx(); continue }
                if (it.audio && SystemClock.elapsedRealtime() - it.at > 60) { audioDelay.droppedLate(); continue }
                if (it.audio && transport.shouldDropAudio()) {
                    audioDelay.droppedOverflow()
                    continue
                }
                val s = session ?: continue
                transport.write(s.seal(it.channel, it.payload).encoded(), it.audio)
                noteTx()
                // Start the pause after the call state goes out, even if a slow record held up the ring.
                if (it.pauseBulkAfter) bulkPausedUntil = SystemClock.elapsedRealtime() + CALL_SETUP_BULK_PAUSE_MS
                if (it.audio) {
                    audioDelay.written((System.nanoTime() - it.atNs) / 1e6)
                    if (transport.label == "relay") relayAudioTxCount.incrementAndGet()
                }
            }
        } catch (e: Exception) {
            close("write failed: ${e.message}")
        }
    }

    /** Records of this link each way and when the last one went (link log at close: which direction went quiet). */
    @Volatile private var recordsIn = 0L
    @Volatile private var recordsOut = 0L
    @Volatile private var lastTx = 0L
    private fun noteTx() { recordsOut++; lastTx = SystemClock.elapsedRealtime() }

    private fun traffic(): String {
        val now = SystemClock.elapsedRealtime()
        fun ago(t: Long) = if (t <= 0L) "never" else "${(now - t) / 1000} s ago"
        return " [records in $recordsIn, out $recordsOut; last in ${ago(if (recordsIn > 0) lastRx else 0L)}, last out ${ago(lastTx)}]"
    }

    /** Damaged, duplicate and lost records of this session on a packet transport (protocol §4). */
    private val damage = LinkDamage()

    @Synchronized private fun onBytes(b: ByteArray, n: Int) {
        if (state == State.CLOSED) return
        lastRx = SystemClock.elapsedRealtime()
        try {
            val lenient = transport.packets && state == State.UP
            if (lenient && damage.resyncing) {
                // After a damaged record only a read that starts like one of this session's records is taken.
                reader.clear()
                if (n < LinkDamage.HEAD || !damage.plausible(b.copyOf(LinkDamage.HEAD), session!!.recvCounter)) {
                    partialSince = 0L   // nothing is waiting any more: the stall check must not end the session for it
                    damaged("no record start", log = false)
                    return
                }
            }
            reader.append(b, 0, n)
            while (true) {
                if (lenient && state == State.UP) {
                    val head = reader.peek(LinkDamage.HEAD)
                    if (head != null && !damage.plausible(head, session!!.recvCounter)) { damaged("damaged header"); break }
                }
                val r = try { reader.next() } catch (e: FramingException) { if (!lenient) throw e; damaged("framing: ${e.message}"); null } ?: break
                recordsIn++
                if (lenient && state == State.UP) { if (!openLenient(r)) break } else handle(r)
                if (state == State.CLOSED) return
            }
            partialSince = if (reader.pendingBytes == 0) 0L else partialSince.takeIf { it != 0L } ?: lastRx
        } catch (e: FramingException) {
            close("framing: ${e.message}")
        } catch (e: HandshakeException) {
            close("handshake: ${e.message}")
        } catch (e: SessionException) {
            close("session: ${e.message}")
        } catch (e: Exception) {
            Log.e(TAG, "link error", e)
            close("error: $e")
        }
    }

    /** A record of an established session on a packet transport; false when the rest of this read is dropped. */
    private fun openLenient(r: Record): Boolean = when (val o = session!!.openLenient(r)) {
        is SecureSession.Opened.Ok -> {
            damage.ok(o.skipped)
            if (o.skipped > 0) listener.onRecordsLost(this)
            // Rate-limited as the drops are: at ~11 a minute the link log (600 lines) would hold nothing else within the hour.
            if (o.skipped > 0 && damage.logsLoss()) LinkLog.add("link ($name, ${transport.label}): ${o.skipped} record(s) " +
                "never arrived, session kept (${damage.lost} this session)")
            dispatch(o.channel, o.payload)
            true
        }
        is SecureSession.Opened.Dropped -> {
            val dup = o.why == "duplicate"
            damaged(o.why, resync = !dup)
            dup
        }
    }

    /**
     * Drops a record (or a read) that cannot be used ([LinkDamage]): with [resync] everything waiting goes too and later
     * reads are skipped until one starts like a record. Too many within a short time end the session as before.
     */
    private fun damaged(why: String, resync: Boolean = true, log: Boolean = true) {
        if (resync) reader.clear()
        val kept = damage.drop(SystemClock.elapsedRealtime(), resync)
        if (log && damage.logs()) LinkLog.add("link ($name, ${transport.label}): dropped a record ($why), session kept " +
            "(${damage.dropped} dropped, ${damage.lost} never arrived this session)")
        if (!kept) close("session: too many damaged records (${damage.dropped} dropped, last: $why)")
        else listener.onRecordsLost(this)
    }

    private fun dispatch(ch: Int, payload: ByteArray) {
        when (ch) {
            Proto.CH_CONTROL -> listener.onMessage(this, Message.parse(payload))
            Proto.CH_AUDIO -> {
                if (transport.label == "relay") relayAudioRxCount.incrementAndGet()
                listener.onAudio(this, payload)
            }
            else -> Log.w(TAG, "unknown channel $ch")
        }
    }

    /** Delivers authenticated RTC audio under the same connection monitor as decrypted relay records. */
    fun deliverSideAudio(payload: ByteArray, allowClosed: Boolean = false) = synchronized(this) {
        if (state == State.UP || allowClosed) listener.onAudio(this, payload)
    }

    private fun handle(r: Record) {
        when (state) {
            State.HELLO -> {
                if (r.kind != Kind.HELLO) throw HandshakeException("expected HELLO, got ${r.kind}")
                val hs = PeripheralHandshake(keys.staticPrivate)
                handshake = hs
                val reply = if (!listener.admits(this)) Record(Kind.REJECT, byteArrayOf(app.tether.core.Reject.BUSY.toByte()))
                    else hs.receiveHello(r, { k -> keys.isKnown(k) }) { k -> keys.tokenFor(k) }
                sendRaw(reply)
                if (reply.kind == Kind.REJECT) {
                    Log.i(TAG, "rejected hello: reason ${reply.body[0]}")
                    // Let the REJECT go out before closing.
                    Thread { Thread.sleep(300); close("rejected") }.start()
                    state = State.FINISH
                    handshake = null
                    return
                }
                pairing = hs.hello!!.mode == Proto.MODE_PAIR
                pendingStatic = hs.hello!!.staticKey
                state = State.FINISH
            }
            State.FINISH -> {
                val hs = handshake ?: throw HandshakeException("rejected peer kept talking")
                val (s, fin) = hs.receiveFinish(r)
                if (pairing && transport.label == "memory") {
                    keys.closePairing() // on-device test session: never replaces the real pairing
                } else if (pairing) {
                    // Name and kind arrive with the first sync; until then it is listed as a new device.
                    keys.addCentral(pendingStatic!!, keys.central(pendingStatic)?.name ?: "New device")
                    keys.completePairing(pendingStatic!!)
                    Log.i(TAG, "paired with new central (${keys.centrals().size} paired)")
                }
                session = s
                peerKey = pendingStatic
                sendRaw(fin)
                state = State.UP
                upAt = SystemClock.elapsedRealtime()
                Log.i(TAG, "link up via ${transport.label} (${if (pairing) "pair" else "resume"})")
                listener.onEstablished(this, pairing)
            }
            State.UP -> {
                // A central that dropped its side (and kept the GATT connection, as iOS does over classic
                // Bluetooth) starts again with a HELLO on the same pipe: end this session and hand the HELLO to a
                // new one, instead of failing "not sealed" and leaving the central waiting for an answer.
                if (r.kind == Kind.HELLO && transport is GattTransport) {
                    val t = transport
                    close("peer started a new session")
                    t.peerRestarted(r.encoded())
                    return
                }
                val (ch, payload) = session!!.open(r)
                dispatch(ch, payload)
            }
            State.CLOSED -> Unit
        }
    }

    fun close(reason: String) {
        synchronized(this) {
            if (state == State.CLOSED) return
            val wasUp = state == State.UP
            state = State.CLOSED
            audioSidePath = null
            Log.i(TAG, "link closed (${transport.label}): $reason")
            val lasted = if (upAt > 0) " after ${(SystemClock.elapsedRealtime() - upAt) / 1000} s" else ""
            val dmg = if (damage.dropped > 0 || damage.lost > 0) " (${damage.dropped} damaged records dropped, ${damage.lost} never arrived)" else ""
            LinkLog.add("link down ($name, ${transport.label})$lasted: $reason$dmg${traffic()}")
            if (!wasUp) { transport.close(); return }
        }
        // We end it (not the iPhone, not a dead link): wake the iPhone app first. A suspended app is not woken for its
        // closed channel and only noticed ~30 s later, when iOS dropped the idle connection (seen 2026-11-22).
        if (reason != "transport closed" && transport.label != "memory") LinkService.running?.peripheral?.wake(transport.address)
        transport.close()
        listener.onClosed(this)
    }

    companion object {
        const val TAG = "Tether"
        private const val CALL_SETUP_BULK_PAUSE_MS = 750L
    }
}
