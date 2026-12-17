package app.tether

import android.app.ActivityManager
import android.app.Application
import android.app.ApplicationExitInfo
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import app.tether.data.CallLogRepo
import app.tether.data.ContactsRepo
import app.tether.data.SimRepo
import app.tether.data.SmsRepo
import app.tether.link.Hub
import app.tether.link.Keys
import app.tether.telecom.CallRegistry
import app.tether.relay.RelayClient
import app.tether.relay.RelayStore
import app.tether.relay.RouteTestResponder
import app.tether.report.PhoneReport
import app.tether.report.ProblemLog
import app.tether.report.ProblemUploader
import app.tether.core.ReportScrubber
import java.io.File
import okhttp3.OkHttpClient
import java.util.concurrent.TimeUnit

class TetherApp : Application() {
    lateinit var keys: Keys; private set
    lateinit var sms: SmsRepo; private set
    lateinit var contacts: ContactsRepo; private set
    lateinit var sims: SimRepo; private set
    lateinit var callLog: CallLogRepo; private set
    lateinit var lists: app.tether.data.Lists; private set
    lateinit var hub: Hub; private set
    lateinit var relay: RelayClient; private set
    internal lateinit var relayStore: RelayStore; private set
    internal lateinit var relayHttp: OkHttpClient; private set
    lateinit var problemLog: ProblemLog; private set
    lateinit var problemUploader: ProblemUploader; private set
    /** Texts a client scheduled, sent from here at their time (also without a client). */
    lateinit var scheduled: app.tether.data.ScheduledSms; private set
    val prefs by lazy { getSharedPreferences("app", Context.MODE_PRIVATE) }

    override fun onCreate() {
        super.onCreate()
        problemLog = ProblemLog(File(filesDir, "problems.json"))
        recordHistoricalProcessExits()
        keys = Keys(this)
        sms = SmsRepo(this)
        contacts = ContactsRepo(this)
        sims = SimRepo(this)
        callLog = CallLogRepo(this, sims)
        lists = app.tether.data.Lists(this)
        CallRegistry.app = this
        val mainHandler = Handler(Looper.getMainLooper())
        relayStore = RelayStore(this)
        relayHttp = OkHttpClient.Builder().pingInterval(30, TimeUnit.SECONDS).build()
        problemUploader = ProblemUploader(
            problemLog, relayStore, relayHttp,
            appDescriptor = { "${getString(R.string.app_name)}, ${PhoneReport.versionName(this)} (${PhoneReport.versionCode(this)}), Android" },
        )
        val routeTest = RouteTestResponder(
            applicationContext,
            relayStore,
            relayHttp,
            sendSignal = { frame -> relay.sendSignal(frame) },
        )
        relay = RelayClient(
            relayStore,
            relayHttp,
            onTransport = { hub.onTransport(it) },
            schedule = { delayMs, block -> mainHandler.postDelayed({ block() }, delayMs) },
            onSignal = routeTest::onSignal,
            problemLog = problemLog,
        )
        relay.addListener {
            if (!relay.connected) routeTest.onRelayDisconnected() else problemUploader.maybeUpload()
        }
        hub = Hub(this)
        scheduled = app.tether.data.ScheduledSms(this)
        installCrashHandler()
        // A boot, an update or any start: the alarm for the next scheduled text (alarms do not survive a reboot).
        runCatching { scheduled.arm() }
        val nm =getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(CH_LINK, getString(R.string.channel_link), NotificationManager.IMPORTANCE_LOW))
        nm.createNotificationChannel(NotificationChannel(CH_CALLS, getString(R.string.channel_calls), NotificationManager.IMPORTANCE_HIGH))
        nm.createNotificationChannel(NotificationChannel(CH_SETUP, getString(R.string.channel_setup), NotificationManager.IMPORTANCE_HIGH))
        nm.createNotificationChannel(NotificationChannel(CH_FIND, getString(R.string.channel_find), NotificationManager.IMPORTANCE_HIGH))
        nm.createNotificationChannel(NotificationChannel(CH_MISSED, getString(R.string.channel_missed), NotificationManager.IMPORTANCE_DEFAULT))
        ensureLinkService()
    }

    /** Records a scrubbed crash before handing it to Android's existing uncaught-exception handler. */
    private fun installCrashHandler() {
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        val names = runCatching {
            PhoneReport.privateNames(this) + contacts.all(withPhotos = false).map { it.name }
        }.getOrDefault(emptyList())
        val scrubber = ReportScrubber(names = names)
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            val rawMessage = error.message.orEmpty()
            val safeMessage = relayStore.savedConfig?.let { config ->
                rawMessage.replace(config.room, "#").replace(config.phoneSecret, "#").replace(config.clientSecret, "#")
            } ?: rawMessage
            val message = scrubber.scrub(safeMessage).take(24)
            val frames = error.stackTrace.asSequence()
                .filter { it.className.startsWith("app.tether.") }
                .take(5)
                .joinToString("|") { "${it.className.removePrefix("app.tether.").takeLast(14)}.${it.methodName.take(8)}:${it.lineNumber}" }
            runCatching {
                problemLog.record("error", "crash", buildString {
                    append(error.javaClass.simpleName.take(16))
                    if (message.isNotEmpty()) append(": ").append(message)
                    if (frames.isNotEmpty()) append("; ").append(frames)
                })
            }
            if (previous != null) previous.uncaughtException(thread, error)
            else {
                android.os.Process.killProcess(android.os.Process.myPid())
                kotlin.system.exitProcess(10)
            }
        }
    }

    private fun recordHistoricalProcessExits() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        val prefs = getSharedPreferences("problem_log", Context.MODE_PRIVATE)
        val lastSeen = prefs.getLong("last_exit_timestamp", 0L)
        val exits = runCatching {
            getSystemService(ActivityManager::class.java)?.getHistoricalProcessExitReasons(packageName, 0, 20).orEmpty()
        }.getOrElse { return }
        var newest = lastSeen
        for (exit in exits.asSequence().filter { it.timestamp > lastSeen }.sortedBy { it.timestamp }) {
            newest = maxOf(newest, exit.timestamp)
            when (exit.reason) {
                ApplicationExitInfo.REASON_ANR ->
                    problemLog.record("error", "exit.anr", "previous process exited after an ANR")
                ApplicationExitInfo.REASON_CRASH_NATIVE ->
                    problemLog.record("error", "exit.native_crash", "previous process had a native crash")
                ApplicationExitInfo.REASON_LOW_MEMORY ->
                    problemLog.record("warn", "exit.lowmem", "previous process exited under low memory")
                ApplicationExitInfo.REASON_CRASH -> if (!problemLog.hasRecent("crash", exit.timestamp, 120_000L)) {
                    problemLog.record("error", "crash", "previous process crashed without exception details")
                }
            }
        }
        if (newest > lastSeen) prefs.edit().putLong("last_exit_timestamp", newest).commit()
    }

    /**
     * Whatever started this process (a call, a notification action, a debug hook, a late boot or update broadcast),
     * the link service should be running once the app is set up: Samsung sometimes holds back MY_PACKAGE_REPLACED
     * after an update, and until then nothing would start it, so the iPhone could not link and calls were not bridged.
     * An app exempt from battery optimisation (part of setup) may start it from the background; refusals are logged.
     */
    private fun ensureLinkService() {
        if (app.tether.link.LinkService.running != null) return
        val bt = if (android.os.Build.VERSION.SDK_INT >= 31) android.Manifest.permission.BLUETOOTH_ADVERTISE else android.Manifest.permission.BLUETOOTH
        if (checkSelfPermission(bt) != android.content.pm.PackageManager.PERMISSION_GRANTED) return   // not set up yet
        try { app.tether.link.LinkService.start(this) }
        catch (t: Throwable) { android.util.Log.w("Tether", "link service not started at process start: ${t.javaClass.simpleName}") }
    }

    /** Same path as the notification's RemoteInput: pair with adbd, grant ourselves what we need, start the helper. */
    fun adbPairAndBootstrap(code: String): String {
        app.tether.adb.Adb.get(this).pairWithCode(code)
        prefs.edit().putBoolean("adb_paired", true).apply()
        val grants = app.tether.adb.Adb.bootstrap(this)
        val helper = hub.helper.ensureRunning() ?: "helper running"
        hub.refresh()
        return "paired; grants: ${grants.trim().ifEmpty { "ok" }}; $helper"
    }

    fun adbShell(cmd: String): String = app.tether.adb.Adb.get(this).shell(cmd)

    companion object {
        const val CH_LINK = "link"
        const val CH_CALLS = "calls"
        const val CH_SETUP = "setup"
        const val CH_FIND = "find"
        /** Missed calls on the phone itself (Telecom leaves them to the default phone app: MissedCalls). */
        const val CH_MISSED = "missed"
    }
}
