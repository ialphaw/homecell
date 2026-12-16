package app.tether.ui

import android.app.AlertDialog
import android.graphics.Bitmap
import android.graphics.Color
import android.os.Bundle
import android.view.Gravity
import android.widget.ImageView
import android.widget.LinearLayout
import app.tether.R
import app.tether.core.PairingCode
import app.tether.relay.RelayStore
import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter

/**
 * Pairing: the QR code with its countdown, the code for Cellular 1.1, and the paired devices (each can be removed).
 * When a new device pairs while this screen is open, it turns into the success screen: a summary of what now works
 * and Done.
 */
class PairActivity : Screen() {
    private var qrUntil = 0L
    private var qrBitmap: Bitmap? = null
    private var qrLegacy = false
    private var pairedAtOpen = -1
    private var newDevice: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        pairedAtOpen = app.keys.centrals().size
        showCode()
    }

    override fun onResume() {
        super.onResume()
        tick()
    }

    private fun tick() {
        main.postDelayed({ if (qrUntil > 0) render(); tick() }, 1000)
    }

    private fun showCode() {
        qrLegacy = false
        drawQr(app.keys.openPairing())
        qrUntil = app.keys.pairingExpiry
    }

    /** The QR code holds the `tether://pair?c=…` link (the iPhone's Camera opens it in Cellular), or for Cellular 1.1
     *  the `tether1:` form of the same code. */
    private fun drawQr(code: PairingCode) {
        val size = 720
        val link = if (qrLegacy) code.encode() else {
            val pairing = code.link()
            RelayStore(applicationContext).savedConfig?.let { "$pairing&r=${it.pairParam()}" } ?: pairing
        }
        val m = QRCodeWriter().encode(link, BarcodeFormat.QR_CODE, size, size,
            mapOf(EncodeHintType.MARGIN to 1))
        val px = IntArray(size * size) { if (m[it % size, it / size]) Color.BLACK else Color.WHITE }   // theme: ok, a QR code must be black on white
        qrBitmap = Bitmap.createBitmap(px, size, size, Bitmap.Config.ARGB_8888)
    }

    override fun build() {
        val centrals = app.keys.centrals()
        if (newDevice == null && pairedAtOpen >= 0 && centrals.size > pairedAtOpen) newDevice = centrals.last().name
        newDevice?.let { success(it); return }

        topBar(getString(R.string.ui_pair_title), true)
        val remaining = (qrUntil - System.currentTimeMillis()) / 1000
        val codeCard = card()
        codeCard.gravity = Gravity.CENTER_HORIZONTAL
        if (qrUntil > 0 && remaining > 0 && app.keys.currentToken() != null) {
            codeCard.addView(ImageView(this).apply {
                setImageBitmap(qrBitmap); adjustViewBounds = true
                contentDescription = getString(R.string.ui_pair_scan)
            }, LinearLayout.LayoutParams(dp(232), dp(232)).apply { gravity = Gravity.CENTER_HORIZONTAL; topMargin = dp(8); bottomMargin = dp(16) })
            codeCard.addView(centered(text(getString(R.string.ui_pair_scan), 16f, medium = true)))
            codeCard.addView(centered(muted(getString(if (qrLegacy) R.string.pair_hint_old else R.string.ui_pair_scan_sub))),
                LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(8) })
            chips(codeCard, chip(getString(R.string.ui_expires_in, remaining / 60, remaining % 60), R.drawable.ic_ui_schedule) {})
            (codeCard.getChildAt(codeCard.childCount - 1).layoutParams as LinearLayout.LayoutParams).gravity = Gravity.CENTER_HORIZONTAL
            (codeCard.getChildAt(codeCard.childCount - 1) as LinearLayout).gravity = Gravity.CENTER_HORIZONTAL
            codeCard.addView(link(getString(if (qrLegacy) R.string.pair_new_code else R.string.ui_pair_old_app)) {
                qrLegacy = !qrLegacy; app.keys.openPairingCurrent()?.let { drawQr(it) }; render()
            }, LinearLayout.LayoutParams(-2, -2).apply { gravity = Gravity.CENTER_HORIZONTAL; topMargin = dp(4) })
        } else {
            qrUntil = 0; qrBitmap = null
            codeCard.addView(iconCircle(R.drawable.ic_ui_qr_code_2, Tone.NEUTRAL, 56).apply {
                (layoutParams as LinearLayout.LayoutParams).apply { gravity = Gravity.CENTER_HORIZONTAL; topMargin = dp(8); bottomMargin = dp(12) }
            })
            codeCard.addView(centered(text(getString(R.string.ui_code_expired), 16f, medium = true)))
            codeCard.addView(centered(muted(getString(R.string.ui_code_expired_sub))), LinearLayout.LayoutParams(-1, -2).apply { bottomMargin = dp(8) })
        }

        val list = card()
        header(list, getString(R.string.ui_paired_devices_title))
        if (centrals.isEmpty()) list.addView(muted(getString(R.string.ui_no_devices)).apply { setPadding(0, dp(4), 0, dp(8)) })
        val live = app.hub.targets()
        for (c in centrals) {
            val on = live.any { it.peerKey.contentEquals(c.key) }
            row(list, if (c.kind == "iphone") R.drawable.ic_ui_smartphone else R.drawable.ic_ui_devices, if (on) Tone.OK else Tone.NEUTRAL,
                c.name, getString(if (on) R.string.state_connected else R.string.ui_not_nearby),
                end = link(getString(R.string.unpair)) { unpair(c) })
        }

        if (qrUntil == 0L) primary(getString(R.string.ui_new_code)) { showCode(); render() }
    }

    private fun unpair(c: app.tether.link.Keys.Central) {
        AlertDialog.Builder(this).setMessage(getString(R.string.unpair_confirm_named, c.name))
            .setPositiveButton(R.string.unpair) { _, _ ->
                app.keys.removeCentral(c.key)
                app.hub.conns.filter { it.peerKey.contentEquals(c.key) }.forEach { it.close("unpaired") }
                pairedAtOpen = app.keys.centrals().size
                render()
            }
            .setNegativeButton(android.R.string.cancel, null).show()
    }

    /** The moment pairing works: what now happens, in a sentence, and what is ready. */
    private fun success(name: String) {
        spacer(48)
        content.addView(iconCircle(R.drawable.ic_ui_check_circle, Tone.OK, 80).apply {
            (layoutParams as LinearLayout.LayoutParams).apply { gravity = Gravity.CENTER_HORIZONTAL; bottomMargin = dp(24) }
        })
        content.addView(centered(text(getString(R.string.ui_all_set), 22f, medium = true)))
        content.addView(centered(text(getString(R.string.ui_all_set_body), 14f, R.color.muted)),
            LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(8); bottomMargin = dp(24) })
        val c = card()
        val linked = app.hub.targets().isNotEmpty()
        row(c, R.drawable.ic_ui_smartphone, if (linked) Tone.OK else Tone.NEUTRAL, name,
            end = value(getString(if (linked) R.string.state_connected else R.string.ui_paired)))
        row(c, R.drawable.ic_ui_mic, if (helperRunning()) Tone.OK else Tone.WARN, getString(R.string.ui_call_audio),
            end = value(getString(if (helperRunning()) R.string.ui_audio_working else R.string.ui_audio_stopped)))
        row(c, R.drawable.ic_ui_lock, Tone.OK, getString(R.string.ui_encryption), end = value(getString(R.string.ui_end_to_end)))
        primary(getString(R.string.ui_done)) { finish() }
    }

    private fun centered(v: android.widget.TextView) = v.apply {
        gravity = Gravity.CENTER_HORIZONTAL; textAlignment = android.view.View.TEXT_ALIGNMENT_CENTER
    }
}
