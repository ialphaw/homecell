package app.tether.ui

import android.app.AlertDialog
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.text.method.PasswordTransformationMethod
import android.view.View
import android.view.ViewGroup
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.Toast
import app.tether.R
import app.tether.relay.RelayConfig
import app.tether.relay.RelayPush
import app.tether.relay.RelayPushResult
import app.tether.relay.RelayRooms
import app.tether.relay.RelayStore
import java.lang.ref.WeakReference
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors
import okhttp3.OkHttpClient

/** Configures the phone's Cloudflare room and shows the relay and Bark connection state. */
class RelayActivity : Screen() {
    private val store by lazy { RelayStore(applicationContext) }
    private val roomHttp by lazy { OkHttpClient() }
    private val roomExecutor = Executors.newSingleThreadExecutor()
    private val relayCallbackHandler = Handler(Looper.getMainLooper())
    private val roomCallbackHandler = Handler(Looper.getMainLooper())
    @Volatile private var relayScreenActive = false
    private var lastFocusedInput: EditText? = null
    private var creating = false
    private var error: String? = null
    private lateinit var urlField: EditText
    private lateinit var tokenField: EditText
    private val relayListener: () -> Unit = {
        if (relayScreenActive) relayCallbackHandler.post {
            if (relayScreenActive && !isFinishing && !isDestroyed) render()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        urlField = editField(getString(R.string.relay_url_hint)).apply {
            setText(store.savedConfig?.baseUrl ?: RelayConfig.DEFAULT_URL)
            setOnFocusChangeListener { _, hasFocus -> inputFocusChanged(this, hasFocus) }
        }
        tokenField = editField(getString(R.string.relay_token_hint), password = true).apply {
            setOnFocusChangeListener { _, hasFocus -> inputFocusChanged(this, hasFocus) }
        }
    }

    override fun onResume() {
        super.onResume()
        relayScreenActive = true
        app.relay.addListener(relayListener)
    }

    override fun onPause() {
        relayScreenActive = false
        app.relay.removeListener(relayListener)
        relayCallbackHandler.removeCallbacksAndMessages(null)
        super.onPause()
    }

    override fun onDestroy() {
        roomExecutor.shutdown()
        super.onDestroy()
    }

    override fun build() {
        topBar(getString(R.string.relay_title), true)

        val setup = card()
        header(setup, getString(R.string.relay_setup))
        setup.addView(text(getString(R.string.relay_url_label), 12f, R.color.muted, medium = true))
        (urlField.parent as? ViewGroup)?.removeView(urlField)
        setup.addView(urlField, LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(4); bottomMargin = dp(12) })
        setup.addView(text(getString(R.string.relay_token_label), 12f, R.color.muted, medium = true))
        (tokenField.parent as? ViewGroup)?.removeView(tokenField)
        setup.addView(tokenField, LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(4) })
        setup.addView(muted(getString(R.string.relay_token_note)).apply { setPadding(0, dp(8), 0, dp(4)) })
        error?.let { setup.addView(text(it, 12f, R.color.bad).apply { setPadding(0, dp(4), 0, dp(4)) }) }
        chips(setup, chip(getString(if (creating) R.string.relay_creating else R.string.relay_create_room)) {
            createRoom()
        }.apply { isEnabled = !creating })

        val status = card()
        header(status, getString(R.string.relay_status))
        val config = store.config
        row(status, null, Tone.NEUTRAL, getString(R.string.relay_room),
            end = value(config?.room?.take(6)?.plus("…") ?: getString(R.string.relay_not_created)))
        if (config != null && RelayConfig.TEST_RELAY_URL.isNotEmpty()) {
            row(status, null, Tone.NEUTRAL, getString(R.string.relay_test_relay), getString(R.string.relay_test_relay_note),
                end = toggle(store.useTestRelay, getString(R.string.relay_test_relay)) { on -> setTestRelay(on) })
            if (store.useTestRelay) {
                row(status, null, Tone.NEUTRAL, getString(R.string.relay_test_relay_turn),
                    getString(R.string.relay_test_relay_turn_note),
                    end = toggle(store.forceTestRelayTurn, getString(R.string.relay_test_relay_turn)) { on ->
                        store.forceTestRelayTurn = on
                    })
            }
        }
        row(status, null, if (app.relay.connected) Tone.OK else Tone.NEUTRAL, getString(R.string.relay_connected),
            end = value(yesNo(app.relay.connected), if (app.relay.connected) Tone.OK else null))
        row(status, null, if (app.relay.peerUp) Tone.OK else Tone.NEUTRAL, getString(R.string.relay_iphone_online),
            end = value(yesNo(app.relay.peerUp), if (app.relay.peerUp) Tone.OK else null))
        row(status, null, if (app.relay.hasBarkConfig) Tone.OK else Tone.NEUTRAL, getString(R.string.relay_bark),
            end = value(yesNo(app.relay.hasBarkConfig), if (app.relay.hasBarkConfig) Tone.OK else null))
        row(status, null, Tone.NEUTRAL, getString(R.string.relay_last_push),
            end = value(formatLastPush(store.lastPush)))
        chips(status, chip(getString(R.string.relay_test_push)) { testPush() })
        if (config != null) chips(status, chip(getString(R.string.relay_remove_room)) { confirmRemove() })
        lastFocusedInput?.takeIf { it === urlField || it === tokenField }?.requestFocus()
    }

    /**
     * Moves the same room to or from the built-in test relay and reconnects. Turning it on with an enrollment token
     * in the field first registers the room there; without one the room must already exist on the test relay.
     */
    private fun setTestRelay(on: Boolean) {
        if (on == store.useTestRelay) return
        val saved = store.savedConfig ?: return
        val token = tokenField.text.toString()
        tokenField.setText("")
        error = null
        val app = app
        val store = store
        val http = roomHttp
        val mainHandler = roomCallbackHandler
        val screen = WeakReference(this)
        roomExecutor.execute {
            val failure = if (on && token.isNotBlank()) {
                RelayRooms.enroll(http, saved.copy(baseUrl = RelayConfig.TEST_RELAY_URL), token).exceptionOrNull()
            } else {
                null
            }
            if (failure == null) {
                app.relay.stop()
                store.useTestRelay = on
                app.relay.start()
            }
            mainHandler.post {
                val activity = screen.get() ?: return@post
                if (activity.isFinishing || activity.isDestroyed) return@post
                activity.error = when (failure) {
                    null -> null
                    is RelayRooms.HttpFailure -> if (failure.status == 401) {
                        activity.getString(R.string.relay_enrollment_rejected)
                    } else {
                        activity.getString(R.string.relay_http_error, failure.status)
                    }
                    else -> activity.getString(R.string.relay_network_error)
                }
                activity.render()
            }
        }
    }

    private fun inputFocusChanged(field: EditText, hasFocus: Boolean) {
        if (hasFocus) {
            lastFocusedInput = field
        } else {
            roomCallbackHandler.post {
                if (!urlField.hasFocus() && !tokenField.hasFocus()) lastFocusedInput = null
            }
        }
    }

    private fun formatLastPush(result: RelayPushResult?): String {
        if (result == null) return getString(R.string.relay_no_push)
        val time = SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date(result.timestampMs))
        val details = when {
            result.sent -> getString(R.string.relay_push_sent, result.status)
            result.reason == "foreground" -> getString(R.string.relay_push_skipped_foreground)
            result.reason == "network" -> getString(R.string.relay_push_failed_network)
            else -> getString(R.string.relay_push_failed_status, result.status)
        }
        return getString(R.string.relay_last_push_format, time, details)
    }

    private fun editField(hintText: String, password: Boolean = false) = EditText(this).apply {
        hint = hintText
        textSize = 14f
        setTextColor(col(R.color.text))
        setHintTextColor(col(R.color.muted))
        inputType = if (password) InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
            else InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
        if (password) transformationMethod = PasswordTransformationMethod.getInstance()
        textDirection = View.TEXT_DIRECTION_LTR
        textAlignment = View.TEXT_ALIGNMENT_VIEW_START
        isSingleLine = true
        minHeight = dp(48)
        setPadding(dp(12), dp(8), dp(12), dp(8))
        background = shape(R.color.background, 12)
        isSaveEnabled = false
        importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO
    }

    private fun createRoom() {
        if (creating) return
        if (store.config != null) {
            AlertDialog.Builder(this)
                .setMessage(R.string.relay_replace_room_confirm)
                .setPositiveButton(R.string.relay_create_room) { _, _ -> createRoomConfirmed() }
                .setNegativeButton(android.R.string.cancel, null)
                .show()
            return
        }
        createRoomConfirmed()
    }

    private fun createRoomConfirmed() {
        val normalized = RelayRooms.normalizeBaseUrl(urlField.text.toString())
        if (normalized == null) {
            error = getString(R.string.relay_invalid_url)
            render()
            return
        }
        val enrollmentToken = tokenField.text.toString()
        if (enrollmentToken.isBlank()) {
            error = getString(R.string.relay_token_required)
            render()
            return
        }

        urlField.setText(normalized)
        tokenField.setText("")
        error = null
        creating = true
        render()

        val app = app
        val store = store
        val http = roomHttp
        val mainHandler = roomCallbackHandler
        val screen = WeakReference(this)
        roomExecutor.execute {
            val result = RelayRooms.create(http, normalized, enrollmentToken)
            val config = result.getOrNull()
            if (config != null) {
                app.relay.stop()
                store.config = config
                app.relay.start()
            }
            mainHandler.post {
                val activity = screen.get() ?: return@post
                if (activity.isFinishing || activity.isDestroyed) return@post
                activity.creating = false
                activity.error = if (config == null) {
                    when (val failure = result.exceptionOrNull()) {
                        is RelayRooms.InvalidUrl -> activity.getString(R.string.relay_invalid_url)
                        is RelayRooms.HttpFailure -> if (failure.status == 401) {
                            activity.getString(R.string.relay_enrollment_rejected)
                        } else {
                            activity.getString(R.string.relay_http_error, failure.status)
                        }
                        else -> activity.getString(R.string.relay_network_error)
                    }
                } else {
                    null
                }
                if (config != null && activity.relayScreenActive) {
                    Toast.makeText(activity, R.string.relay_create_success, Toast.LENGTH_SHORT).show()
                }
                if (activity.relayScreenActive) activity.render()
            }
        }
    }

    private fun testPush() {
        val sent = app.relay.push(
            RelayPush.test(getString(R.string.relay_test_push_body, app.keys.deviceName())),
            force = true,
        )
        Toast.makeText(
            this,
            if (sent) R.string.relay_push_requested else R.string.relay_push_not_ready,
            if (sent) Toast.LENGTH_SHORT else Toast.LENGTH_LONG,
        ).show()
    }

    private fun confirmRemove() {
        AlertDialog.Builder(this)
            .setMessage(R.string.relay_remove_confirm)
            .setPositiveButton(R.string.relay_remove_room) { _, _ ->
                store.clear()
                app.relay.stop()
                error = null
                render()
            }
            .setNegativeButton(android.R.string.cancel, null)
            .show()
    }

    private fun yesNo(value: Boolean) = getString(if (value) R.string.relay_yes else R.string.relay_no)
}
