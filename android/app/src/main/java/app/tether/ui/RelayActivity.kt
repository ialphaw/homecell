package app.tether.ui

import android.app.AlertDialog
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.text.method.PasswordTransformationMethod
import android.view.View
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.Toast
import app.tether.R
import app.tether.relay.RelayConfig
import app.tether.relay.RelayPush
import app.tether.relay.RelayRooms
import app.tether.relay.RelayStore
import java.lang.ref.WeakReference
import java.util.concurrent.Executors
import okhttp3.OkHttpClient

/** Configures the phone's Cloudflare room and shows the relay and Bark connection state. */
class RelayActivity : Screen() {
    private val store by lazy { RelayStore(applicationContext) }
    private val roomHttp by lazy { OkHttpClient() }
    private val roomExecutor = Executors.newSingleThreadExecutor()
    private var urlValue: String? = null
    private var creating = false
    private var error: String? = null
    private var urlField: EditText? = null
    private var tokenField: EditText? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        urlValue = store.config?.baseUrl ?: RelayConfig.DEFAULT_URL

        // RelayClient callbacks arrive on OkHttp's thread. Keep this long-lived listener from retaining a finished screen.
        val screen = WeakReference(this)
        val mainHandler = Handler(Looper.getMainLooper())
        app.relay.addListener {
            mainHandler.post {
                screen.get()?.takeUnless { it.isFinishing || it.isDestroyed }?.render()
            }
        }
    }

    override fun onDestroy() {
        roomExecutor.shutdown()
        super.onDestroy()
    }

    override fun build() {
        urlValue = urlField?.text?.toString() ?: urlValue ?: RelayConfig.DEFAULT_URL
        topBar(getString(R.string.relay_title), true)

        val setup = card()
        header(setup, getString(R.string.relay_setup))
        setup.addView(text(getString(R.string.relay_url_label), 12f, R.color.muted, medium = true))
        val url = editField(getString(R.string.relay_url_hint)).apply {
            setText(urlValue)
            isSingleLine = true
        }
        urlField = url
        setup.addView(url, LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(4); bottomMargin = dp(12) })
        setup.addView(text(getString(R.string.relay_token_label), 12f, R.color.muted, medium = true))
        val token = editField(getString(R.string.relay_token_hint), password = true)
        tokenField = token
        setup.addView(token, LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(4) })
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
        row(status, null, if (app.relay.connected) Tone.OK else Tone.NEUTRAL, getString(R.string.relay_connected),
            end = value(yesNo(app.relay.connected), if (app.relay.connected) Tone.OK else null))
        row(status, null, if (app.relay.peerUp) Tone.OK else Tone.NEUTRAL, getString(R.string.relay_iphone_online),
            end = value(yesNo(app.relay.peerUp), if (app.relay.peerUp) Tone.OK else null))
        row(status, null, if (app.relay.hasBarkConfig) Tone.OK else Tone.NEUTRAL, getString(R.string.relay_bark),
            end = value(yesNo(app.relay.hasBarkConfig), if (app.relay.hasBarkConfig) Tone.OK else null))
        row(status, null, Tone.NEUTRAL, getString(R.string.relay_last_push),
            end = value(store.lastPush ?: getString(R.string.relay_no_push)))
        chips(status, chip(getString(R.string.relay_test_push)) { testPush() })
        if (config != null) chips(status, chip(getString(R.string.relay_remove_room)) { confirmRemove() })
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
        val normalized = RelayRooms.normalizeBaseUrl(urlField?.text?.toString().orEmpty())
        if (normalized == null) {
            error = getString(R.string.relay_invalid_url)
            render()
            return
        }
        val enrollmentToken = tokenField?.text?.toString().orEmpty()
        if (enrollmentToken.isBlank()) {
            error = getString(R.string.relay_token_required)
            render()
            return
        }

        urlValue = normalized
        urlField?.setText(normalized)
        tokenField?.setText("")
        error = null
        creating = true
        render()

        val app = app
        val store = store
        val http = roomHttp
        val mainHandler = main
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
                activity.creating = false
                if (config == null) {
                    activity.error = activity.getString(
                        R.string.relay_create_failed,
                        result.exceptionOrNull()?.message ?: activity.getString(R.string.relay_unknown_error),
                    )
                } else {
                    activity.error = null
                    if (!activity.isFinishing) Toast.makeText(activity, R.string.relay_create_success, Toast.LENGTH_SHORT).show()
                }
                if (!activity.isFinishing && !activity.isDestroyed) activity.render()
            }
        }
    }

    private fun testPush() {
        val sent = app.relay.push(
            RelayPush.sms("Tether", getString(R.string.relay_test_push_body, app.keys.deviceName())),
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
