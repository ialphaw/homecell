package app.tether.ui

import android.app.Activity
import android.content.Intent
import android.content.res.ColorStateList
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.Switch
import android.widget.TextView
import app.tether.R
import app.tether.link.LinkLog
import app.tether.adb.ConnectOrder
import app.tether.adb.Adb
import app.tether.TetherApp
import app.tether.update.Updater

/**
 * The look shared by the app's screens (Home, Pairing, Settings, Help): a scrolling column of rounded cards and, at
 * the bottom where the thumb is, the screen's main action. Four text sizes (22, 16, 14, 12 sp), two weights, spacing
 * on a 4 dp grid, one filled button per screen. Colours come from the palette only (colors.xml); tints are palette
 * colours drawn with a lower alpha. Each screen rebuilds its views in [build] whenever the link, the helper or the
 * update state changes.
 */
abstract class Screen : Activity() {
    protected lateinit var app: TetherApp
    protected lateinit var content: LinearLayout
    protected lateinit var bottom: LinearLayout
    protected val main = Handler(Looper.getMainLooper())
    protected val updater by lazy { Updater.get(this, "Homecell-Android") }
    private val refresh: () -> Unit = { main.post { if (!isFinishing) render() } }

    enum class Tone { ACCENT, OK, WARN, BAD, NEUTRAL }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        app = application as TetherApp
        content = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(16), dp(8), dp(16), dp(16)) }
        bottom = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(16), 0, dp(16), dp(8)) }
        val scroll = ScrollView(this).apply { addView(content); isFillViewport = true }
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(col(R.color.background))
            addView(scroll, LinearLayout.LayoutParams(-1, 0, 1f))
            addView(this@Screen.bottom, LinearLayout.LayoutParams(-1, -2))
        }
        // Android 15 draws apps edge to edge: keep the content clear of the status and navigation bars.
        root.setOnApplyWindowInsetsListener { v, insets ->
            val (top, bot) = if (Build.VERSION.SDK_INT >= 30) {
                val b = insets.getInsets(android.view.WindowInsets.Type.systemBars() or android.view.WindowInsets.Type.displayCutout())
                b.top to b.bottom
            } else @Suppress("DEPRECATION") (insets.systemWindowInsetTop to insets.systemWindowInsetBottom)
            v.setPadding(0, top, 0, bot)
            insets
        }
        setContentView(root)
    }

    override fun attachBaseContext(newBase: android.content.Context) = super.attachBaseContext(Language.wrap(newBase))

    override fun onResume() {
        super.onResume()
        app.hub.addListener(refresh)
        updater.addListener(refresh)
        render()
    }

    override fun onPause() {
        app.hub.removeListener(refresh)
        updater.removeListener(refresh)
        main.removeCallbacksAndMessages(null)
        super.onPause()
    }

    /** Fills [content] and [bottom]. */
    protected abstract fun build()

    protected fun render() {
        content.removeAllViews()
        bottom.removeAllViews()
        build()
    }

    // ------------------------------------------------------------------ sizes and colours

    protected fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()
    protected fun col(id: Int) = getColor(id)
    private fun toneColor(t: Tone) = col(when (t) {
        Tone.ACCENT -> R.color.accent; Tone.OK -> R.color.ok; Tone.WARN -> R.color.warn; Tone.BAD -> R.color.bad
        Tone.NEUTRAL -> R.color.muted
    })

    /** A rounded shape in a palette colour at [alpha] (0–255): tinted backgrounds without new colours. */
    protected fun shape(colorId: Int, radiusDp: Int, alpha: Int = 255) = GradientDrawable().apply {
        setColor(col(colorId)); cornerRadius = dp(radiusDp).toFloat(); this.alpha = alpha
    }

    private fun toneShape(t: Tone, radiusDp: Int, alpha: Int) = GradientDrawable().apply {
        setColor(toneColor(t)); cornerRadius = dp(radiusDp).toFloat(); this.alpha = alpha
    }

    // ------------------------------------------------------------------ text

    protected fun text(t: CharSequence, size: Float = 14f, colorId: Int = R.color.text, medium: Boolean = false) =
        TextView(this).apply {
            text = t; textSize = size; setTextColor(col(colorId)); textAlignment = View.TEXT_ALIGNMENT_VIEW_START
            if (medium) typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            setLineSpacing(0f, 1.15f)
        }

    protected fun muted(t: CharSequence, size: Float = 12f) = text(t, size, R.color.muted)

    // ------------------------------------------------------------------ structure

    /** The screen's top line: the title, a back arrow on screens below Home, and icon actions at the end. */
    protected fun topBar(title: String, back: Boolean, vararg actions: Pair<Int, () -> Unit>) {
        val bar = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; minimumHeight = dp(56) }
        if (back) bar.addView(iconButton(R.drawable.ic_ui_arrow_back, R.color.text, getString(R.string.ui_back)) { finish() })
        bar.addView(text(title, if (back) 16f else 22f, medium = true).apply {
            layoutParams = LinearLayout.LayoutParams(0, -2, 1f).apply { marginStart = if (back) dp(4) else dp(4) }
        })
        for ((icon, act) in actions) bar.addView(iconButton(icon, R.color.muted, null, act))
        content.addView(bar, LinearLayout.LayoutParams(-1, -2).apply { bottomMargin = dp(8) })
    }

    private fun iconButton(icon: Int, colorId: Int, description: String?, onClick: () -> Unit) = ImageView(this).apply {
        setImageResource(icon); imageTintList = ColorStateList.valueOf(col(colorId))
        setPadding(dp(12), dp(12), dp(12), dp(12)); background = ripple(true)
        contentDescription = description
        layoutParams = LinearLayout.LayoutParams(dp(48), dp(48))
        setOnClickListener { onClick() }
    }

    /** A rounded card in the content column. */
    protected fun card(parent: LinearLayout = content, tone: Tone? = null): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        setPadding(dp(16), dp(12), dp(16), dp(12))
        background = if (tone == null) shape(R.color.surface, 20) else toneShape(tone, 20, 36)
        parent.addView(this, LinearLayout.LayoutParams(-1, -2).apply { bottomMargin = dp(12) })
    }

    protected fun header(card: LinearLayout, t: String) =
        card.addView(text(t, 12f, R.color.muted, medium = true).apply { setPadding(0, dp(4), 0, dp(4)) })

    protected fun iconCircle(icon: Int, tone: Tone, sizeDp: Int = 32) = ImageView(this).apply {
        setImageResource(icon)
        imageTintList = ColorStateList.valueOf(toneColor(tone))
        background = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(toneColor(tone)); alpha = 36 }
        val pad = sizeDp / 5
        setPadding(dp(pad), dp(pad), dp(pad), dp(pad))
        layoutParams = LinearLayout.LayoutParams(dp(sizeDp), dp(sizeDp))
        importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
    }

    /**
     * One line of a card: an icon in a tinted circle, a title with an optional line under it, and something at the
     * end (a value, a switch, a chevron). Rows after the first get a hairline above them.
     */
    protected fun row(card: LinearLayout, icon: Int?, tone: Tone, title: CharSequence, sub: CharSequence? = null,
                      subTone: Tone? = null, end: View? = null, onClick: (() -> Unit)? = null): LinearLayout {
        if (card.childCount > 0 && card.getChildAt(card.childCount - 1).tag == ROW) {
            card.addView(View(this).apply { background = shape(R.color.muted, 0, 48) }, LinearLayout.LayoutParams(-1, 1))
        }
        val r = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; minimumHeight = dp(48)
            setPadding(0, dp(8), 0, dp(8)); tag = ROW
            if (onClick != null) { background = ripple(false); setOnClickListener { onClick() } }
        }
        if (icon != null) r.addView(iconCircle(icon, tone).apply {
            (layoutParams as LinearLayout.LayoutParams).marginEnd = dp(12)
        })
        val texts = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        texts.addView(text(title, 14f))
        if (sub != null) texts.addView(text(sub, 12f, if (subTone == null) R.color.muted else toneColorId(subTone)))
        r.addView(texts, LinearLayout.LayoutParams(0, -2, 1f))
        if (end != null) r.addView(end.apply {
            (layoutParams as? LinearLayout.LayoutParams ?: LinearLayout.LayoutParams(-2, -2).also { layoutParams = it }).marginStart = dp(8)
        })
        card.addView(r, LinearLayout.LayoutParams(-1, -2))
        return r
    }

    private fun toneColorId(t: Tone) = when (t) {
        Tone.ACCENT -> R.color.accent; Tone.OK -> R.color.ok; Tone.WARN -> R.color.warn; Tone.BAD -> R.color.bad
        Tone.NEUTRAL -> R.color.muted
    }

    protected fun chevron() = ImageView(this).apply {
        setImageResource(R.drawable.ic_ui_chevron_right); imageTintList = ColorStateList.valueOf(col(R.color.muted))
        layoutParams = LinearLayout.LayoutParams(dp(20), dp(20)); importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
    }

    protected fun value(t: CharSequence, tone: Tone? = null) = text(t, 12f, if (tone == null) R.color.muted else toneColorId(tone))

    protected fun link(t: String, onClick: () -> Unit) = text(t, 12f, R.color.accent, medium = true).apply {
        setPadding(dp(8), dp(12), dp(8), dp(12)); background = ripple(false); setOnClickListener { onClick() }
    }

    /** Android's own switch, in the palette's accent. */
    protected fun toggle(on: Boolean, description: String, onChange: (Boolean) -> Unit) = Switch(this).apply {
        isChecked = on; contentDescription = description
        val states = arrayOf(intArrayOf(android.R.attr.state_checked), intArrayOf())
        // The platform track is drawn translucent: accent on, muted off, so both show on a card.
        thumbTintList = ColorStateList(states, intArrayOf(col(R.color.accent), col(R.color.muted)))
        trackTintList = ColorStateList(states, intArrayOf(col(R.color.accent), col(R.color.muted)))
        setOnCheckedChangeListener { _, v -> onChange(v) }
    }

    // ------------------------------------------------------------------ buttons

    /** The screen's one filled button, full width. */
    protected fun primary(t: String, parent: LinearLayout = bottom, onClick: () -> Unit) = parent.addView(
        text(t, 16f, R.color.background, medium = true).apply {
            gravity = Gravity.CENTER; textAlignment = View.TEXT_ALIGNMENT_CENTER; minHeight = dp(48)
            setPadding(dp(16), dp(12), dp(16), dp(12)); background = shape(R.color.accent, 24)
            foreground = ripple(false); isClickable = true; setOnClickListener { onClick() }
            accessibilityDelegate = ButtonRole
        }, LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(8) })

    /** A text button under the filled one (Later, Done). */
    protected fun secondary(t: String, parent: LinearLayout = bottom, onClick: () -> Unit) = parent.addView(
        text(t, 14f, R.color.accent, medium = true).apply {
            gravity = Gravity.CENTER; textAlignment = View.TEXT_ALIGNMENT_CENTER; minHeight = dp(48)
            setPadding(dp(16), dp(12), dp(16), dp(12)); background = ripple(false); setOnClickListener { onClick() }
            accessibilityDelegate = ButtonRole
        }, LinearLayout.LayoutParams(-1, -2))

    /** A small tinted button inside a card. */
    protected fun chip(t: String, icon: Int? = null, onClick: () -> Unit) = TextView(this).apply {
        text = t; textSize = 12f; setTextColor(col(R.color.accent)); typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        gravity = Gravity.CENTER_VERTICAL; minHeight = dp(40); setPadding(dp(16), dp(8), dp(16), dp(8))
        background = toneShape(Tone.ACCENT, 20, 36); foreground = ripple(false)
        if (icon != null) {
            val d = getDrawable(icon)!!.mutate().apply { setTint(col(R.color.accent)); setBounds(0, 0, dp(16), dp(16)) }
            setCompoundDrawablesRelative(d, null, null, null); compoundDrawablePadding = dp(6)
        }
        setOnClickListener { onClick() }; accessibilityDelegate = ButtonRole
    }

    protected fun chips(parent: LinearLayout, vararg views: View) = parent.addView(LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        views.forEachIndexed { i, v -> addView(v, LinearLayout.LayoutParams(-2, -2).apply { if (i > 0) marginStart = dp(8) }) }
    }, LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(12) })

    /** A warning card: what is wrong, in a line or two, and the one thing to do about it. */
    protected fun banner(icon: Int, title: String, body: String?, action: String? = null, onAction: (() -> Unit)? = null) {
        val c = card(tone = Tone.WARN)
        val r = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        r.addView(ImageView(this).apply {
            setImageResource(icon); imageTintList = ColorStateList.valueOf(col(R.color.warn))
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        }, LinearLayout.LayoutParams(dp(24), dp(24)).apply { marginEnd = dp(12); topMargin = dp(2) })
        val texts = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        texts.addView(text(title, 14f, medium = true))
        if (body != null) texts.addView(text(body, 12f, R.color.muted))
        if (action != null && onAction != null) texts.addView(chip(action) { onAction() }, LinearLayout.LayoutParams(-2, -2).apply { topMargin = dp(8) })
        r.addView(texts, LinearLayout.LayoutParams(0, -2, 1f))
        c.addView(r)
    }

    protected fun spacer(h: Int) = content.addView(View(this), LinearLayout.LayoutParams(-1, dp(h)))

    /** Opens a page of the project on GitHub in the browser. */
    protected fun openWeb(url: String) {
        runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
    }

    // ------------------------------------------------------------------ shared actions

    /**
     * What stands between this phone and call audio, most urgent first: Android too old, the phone blocking it, the
     * helper unable to start without Wi-Fi, or likely to stop. Shown as banners on Home and in Help.
     */
    protected fun audioProblems(): List<Problem> {
        val out = ArrayList<Problem>()
        val h = app.hub.audio.helperStatus()
        when (app.hub.helper.audioLevel()) {
            "unavailable" -> out += Problem(R.drawable.ic_ui_mic_off, getString(R.string.ui_audio_unavailable_title), getString(R.string.audio_needs_android11))
            "blocked" -> out += Problem(R.drawable.ic_ui_mic_off, getString(R.string.ui_audio_blocked_title), getString(R.string.audio_blocked))
        }
        // Before call audio is set up, the setup step says what to do; the warning is for a set-up phone that lost it.
        val audioSetUp = wirelessDebuggingDone() || tcpDebuggingOn()
        if (audioSetUp && h.optString("why") == "wifi") out += Problem(R.drawable.ic_ui_mic_off, getString(R.string.ui_no_audio_title),
            getString(R.string.ui_no_audio_wifi), getString(R.string.ui_use_tcp)) { enableTcpAdb() }
        if (h.optBoolean("needsWifi")) out += Problem(R.drawable.ic_ui_wifi, getString(R.string.ui_audio_needs_wifi_title),
            getString(R.string.ui_audio_needs_wifi), getString(R.string.action_usb_debugging)) { turnOnUsbDebugging() }
        if (h.optBoolean("stopsOnUnplug")) out += Problem(R.drawable.ic_ui_warning, getString(R.string.ui_unplug_title), getString(R.string.helper_stops_on_unplug))
        // A call-forwarding mode that may be left on with nothing able to switch it off.
        if (app.hub.audio.callFwdNotice && !helperRunning()) out += Problem(R.drawable.ic_ui_warning, getString(R.string.ui_callfwd_title), getString(R.string.ui_callfwd_body))
        return out
    }

    class Problem(val icon: Int, val title: String, val body: String, val action: String? = null, val onAction: (() -> Unit)? = null)

    protected fun showProblems() = audioProblems().forEach { banner(it.icon, it.title, it.body, it.action, it.onAction) }

    protected fun helperRunning() = app.hub.audio.helperStatus().optString("state") == "running"

    protected fun wirelessDebuggingDone() = Adb.hasSecureSettings(this) && app.prefs.getBoolean("adb_paired", false)

    protected fun tcpDebuggingOn() = app.prefs.getBoolean(Adb.PREF_LEGACY, false)

    protected fun tcpPort() = app.prefs.getInt(Adb.PREF_LEGACY_PORT, ConnectOrder.DEFAULT_LEGACY_PORT)

    protected fun startWirelessDebuggingPairing() {
        Adb.showPairingNotification(this)
        runCatching { startActivity(Intent(android.provider.Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS)) }
    }

    protected fun turnOnUsbDebugging() {
        if (!Adb.enableUsbDebugging(this)) runCatching { startActivity(Intent(android.provider.Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS)) }
        Thread { app.hub.pushStatus() }.start()
        render()
    }

    /** Explains the steps, then (on Enable) connects to adbd's TCP mode, grants what the app needs and starts the helper. */
    protected fun enableTcpAdb() {
        val port = tcpPort()
        android.app.AlertDialog.Builder(this).setMessage(getString(R.string.adb_tcp_howto))
            .setPositiveButton(R.string.action_enable) { _, _ ->
                app.prefs.edit().putBoolean(Adb.PREF_LEGACY, true).apply()
                android.widget.Toast.makeText(this, R.string.adb_tcp_connecting, android.widget.Toast.LENGTH_SHORT).show()
                Thread {
                    Adb.reset()
                    val ok = try { Adb.get(this).ensureConnected() } catch (_: Throwable) { false }
                    if (ok) {
                        runCatching { Adb.bootstrap(this) }
                        app.prefs.edit().putBoolean("adb_paired", true).apply()
                        app.hub.helper.ensureRunning(); app.hub.refresh()
                    }
                    main.post {
                        android.widget.Toast.makeText(this, if (ok) getString(R.string.adb_tcp_connected) else getString(R.string.adb_tcp_failed, port),
                            android.widget.Toast.LENGTH_LONG).show()
                        render()
                    }
                }.start()
            }
            .setNegativeButton(android.R.string.cancel, null).show()
    }

    protected fun turnOffTcpAdb() {
        app.prefs.edit().putBoolean(Adb.PREF_LEGACY, false).apply()
        Adb.reset()
        render()
    }

    /**
     * The link log (the same lines as `tools/dbg.sh linklog`: link, call-audio and mic events, no message text, no
     * numbers), with Share and Copy, so a bug report needs no computer. A header says which app, phone and Android.
     */
    protected fun showLinkLog() {
        LinkLog.init(this)
        val body = LinkLog.tail(600)
        val header = "Homecell ${versionName()} · ${Build.MANUFACTURER} ${Build.MODEL} · Android ${Build.VERSION.RELEASE} (SDK ${Build.VERSION.SDK_INT})"
        val log = header + "\n\n" + body.ifEmpty { getString(R.string.link_log_empty) }
        val view = TextView(this).apply {
            text = log; textSize = 11f; typeface = Typeface.MONOSPACE; setTextIsSelectable(true)
            textDirection = View.TEXT_DIRECTION_LTR; textAlignment = View.TEXT_ALIGNMENT_VIEW_START
            setPadding(dp(16), dp(8), dp(16), dp(8))
        }
        android.app.AlertDialog.Builder(this).setTitle(R.string.link_log).setView(ScrollView(this).apply { addView(view) })
            .setPositiveButton(R.string.action_share) { _, _ ->
                val send = Intent(Intent.ACTION_SEND).setType("text/plain")
                    .putExtra(Intent.EXTRA_SUBJECT, "Homecell link log").putExtra(Intent.EXTRA_TEXT, log)
                runCatching { startActivity(Intent.createChooser(send, getString(R.string.link_log))) }
            }
            .setNeutralButton(R.string.action_copy) { _, _ ->
                getSystemService(android.content.ClipboardManager::class.java)
                    .setPrimaryClip(android.content.ClipData.newPlainText("Homecell link log", log))
                android.widget.Toast.makeText(this, R.string.copied, android.widget.Toast.LENGTH_SHORT).show()
            }
            .setNegativeButton(android.R.string.cancel, null)
            .show()
    }

    protected fun versionName(): String = runCatching { packageManager.getPackageInfo(packageName, 0).versionName }.getOrNull() ?: "?"

    /** The footer line with the version and a link to the project on GitHub. */
    protected fun githubFooter(parent: LinearLayout = content) = parent.addView(
        text(getString(R.string.ui_footer_github, versionName()), 12f, R.color.muted).apply {
            gravity = Gravity.CENTER; textAlignment = View.TEXT_ALIGNMENT_CENTER; minHeight = dp(48)
            setPadding(dp(16), dp(12), dp(16), dp(12)); background = ripple(false)
            val d = getDrawable(R.drawable.ic_ui_code)!!.mutate().apply { setTint(col(R.color.muted)); setBounds(0, 0, dp(16), dp(16)) }
            setCompoundDrawablesRelative(d, null, null, null); compoundDrawablePadding = dp(6)
            setOnClickListener { openWeb(REPO) }
        }, LinearLayout.LayoutParams(-2, -2).apply { gravity = Gravity.CENTER_HORIZONTAL; topMargin = dp(4) })

    private fun ripple(borderless: Boolean) = TypedValue().let { tv ->
        theme.resolveAttribute(if (borderless) android.R.attr.selectableItemBackgroundBorderless else android.R.attr.selectableItemBackground, tv, true)
        getDrawable(tv.resourceId)
    }

    /** TalkBack says "button" for the text views drawn as buttons. */
    private object ButtonRole : View.AccessibilityDelegate() {
        override fun onInitializeAccessibilityNodeInfo(host: View, info: android.view.accessibility.AccessibilityNodeInfo) {
            super.onInitializeAccessibilityNodeInfo(host, info)
            info.className = android.widget.Button::class.java.name
        }
    }

    companion object {
        private const val ROW = "row"
        const val REPO = "https://github.com/ialphaw/homecell"
        const val NEW_ISSUE = "$REPO/issues/new/choose"
        const val SETUP_GUIDE = "$REPO/blob/main/docs/INSTALL.md"
    }
}
