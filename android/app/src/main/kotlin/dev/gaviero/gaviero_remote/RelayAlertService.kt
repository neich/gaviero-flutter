package dev.gaviero.gaviero_remote

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.net.Uri
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import org.json.JSONObject
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URL
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit

/**
 * Always-on agent alerts from gaviero-relay (replaces the ntfy app).
 *
 * A `specialUse` foreground service holds one HTTPS stream per relay
 * (`GET /v1/phone/stream?since=<id>`, NDJSON) and posts a notification for
 * every `notify` event — `agent_waiting` on [CHANNEL_WAITING],
 * `agent_finished` on [CHANNEL_FINISHED]. Tapping it opens
 * `gaviero-remote://open?host=&workspace=&conv=` — the deep link the app
 * already handles. Plain `HttpURLConnection` + `org.json`: no libraries.
 *
 * **Battery.** An idle stream costs one radio wake-up per keepalive line, so
 * the phone asks the relay for one every [KEEPALIVE_S] seconds (an older
 * relay ignores that and keeps sending its own). No wake lock is held while
 * the stream is idle: an incoming packet wakes the phone. A stream that died
 * without a word is found by an alarm that every received line pushes back,
 * so it only ever fires when a line is overdue. The relay keeps alerts for
 * hours and replays what was missed (`since`), so such a gap delays an alert
 * instead of losing it.
 *
 * Delivery while the screen is off is most reliable with the
 * battery-optimisation exemption (it also makes that alarm exact).
 * `Accept-Encoding: identity` stops [HttpURLConnection]'s default gzip
 * request from holding NDJSON lines in a compression window.
 *
 * Config (written by [RelayAlerts] via the MethodChannel) lives in
 * SharedPreferences so the service and [BootReceiver] work with no Flutter
 * engine running.
 */
class RelayAlertService : Service() {
    private val readers = CopyOnWriteArrayList<Reader>()
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    /** The default network; null while there is none. */
    @Volatile private var network: Network? = null
    private lateinit var watchdog: PendingIntent
    private lateinit var reconnectLock: PowerManager.WakeLock
    private val watchdogReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) = onWatchdog()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(
            NotificationChannel(CHANNEL_SERVICE, "Alert connection", NotificationManager.IMPORTANCE_LOW)
                .apply { description = "Keeps the connection that delivers agent alerts" },
        )
        ensureAlertChannels(this)
        reconnectLock = getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "gaviero:relay-reconnect")
            .apply { setReferenceCounted(false) }
        watchdog = PendingIntent.getBroadcast(
            this, 0, Intent(ACTION_WATCHDOG).setPackage(packageName), PendingIntent.FLAG_IMMUTABLE,
        )
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(watchdogReceiver, IntentFilter(ACTION_WATCHDOG), Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(watchdogReceiver, IntentFilter(ACTION_WATCHDOG))
        }
        // Reconnect at once when the network (or the VPN) changes instead of
        // waiting for the watchdog, and stay idle while there is none.
        val cm = getSystemService(ConnectivityManager::class.java)
        val cb = object : ConnectivityManager.NetworkCallback() {
            // Also called right after registering, for the network in use.
            override fun onAvailable(network: Network) = onNetwork(network)
            override fun onLost(network: Network) = onNetwork(null)
        }
        try {
            network = cm.activeNetwork
            cm.registerDefaultNetworkCallback(cb)
            networkCallback = cb
        } catch (e: Exception) {
            Log.w(TAG, "no network callback: ${e.message}")
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val relays = loadRelays(this)
        if (relays.isEmpty()) {
            // startForegroundService requires startForeground even when the
            // config that arrived is empty.
            val empty = Notification.Builder(this, CHANNEL_SERVICE)
                .setContentTitle("Gaviero Remote")
                .setContentText("Alert connection stopped")
                .setSmallIcon(R.mipmap.ic_launcher)
                .build()
            if (Build.VERSION.SDK_INT >= 34) {
                startForeground(ID_ONGOING, empty, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
            } else {
                startForeground(ID_ONGOING, empty)
            }
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
            return START_NOT_STICKY
        }
        val ongoing = Notification.Builder(this, CHANNEL_SERVICE)
            .setContentTitle("Gaviero Remote")
            .setContentText("Listening for agent alerts")
            .setSmallIcon(R.mipmap.ic_launcher)
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(ID_ONGOING, ongoing, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(ID_ONGOING, ongoing)
        }
        if (readers.map { it.relay } == relays) {
            // The app pushes its config on every connect; the same relays
            // keep their streams (names are read when an alert is posted).
            readers.forEach { it.retryNow() }
            return START_STICKY
        }
        // A new config replaces the running readers.
        stopReaders("reconfigured")
        for (relay in relays) readers += Reader(relay).also { it.start() }
        return START_STICKY
    }

    override fun onDestroy() {
        stopReaders("service stopped")
        getSystemService(AlarmManager::class.java).cancel(watchdog)
        unregisterReceiver(watchdogReceiver)
        networkCallback?.let {
            try { getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(it) } catch (_: Exception) {}
        }
        if (reconnectLock.isHeld) reconnectLock.release()
        super.onDestroy()
    }

    private fun stopReaders(why: String) {
        if (readers.isNotEmpty()) Log.i(TAG, "dropping streams: $why")
        val old = readers.toList()
        readers.clear()
        old.forEach { it.close() }
    }

    private fun onNetwork(now: Network?) {
        if (now == network) return
        network = now
        Log.i(TAG, if (now == null) "network lost" else "network changed")
        readers.forEach { it.networkChanged() }
        armWatchdog()
    }

    private fun online() = networkCallback == null || network != null

    /** Set the alarm for the first moment a reader's next line is overdue. */
    @Synchronized
    private fun armWatchdog() {
        val alarms = getSystemService(AlarmManager::class.java)
        val due = readers.minOfOrNull { it.overdueAt() }
        if (due == null || !online()) {
            alarms.cancel(watchdog)
            return
        }
        // Exact without a permission of its own under the battery exemption;
        // otherwise Android may deliver it some minutes late.
        if (Build.VERSION.SDK_INT < 31 || alarms.canScheduleExactAlarms()) {
            alarms.setExactAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, due, watchdog)
        } else {
            alarms.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, due, watchdog)
        }
    }

    private fun onWatchdog() {
        val now = SystemClock.elapsedRealtime()
        val late = readers.filter { it.overdueAt() <= now }
        if (late.isNotEmpty()) {
            // Stay awake for one reconnect; the reader thread does the work.
            reconnectLock.acquire(RECONNECT_WAKE_MS)
            late.forEach { it.overdue() }
        }
        armWatchdog()
    }

    /** Holds one relay's stream, reconnecting until [close]. */
    private inner class Reader(val relay: Relay) : Thread("relay-${relay.baseUrl}") {
        @Volatile private var closed = false
        @Volatile private var conn: HttpURLConnection? = null
        @Volatile private var streaming = false
        /** Last line received, or last attempt to connect. */
        @Volatile private var lastHeard = SystemClock.elapsedRealtime()
        @Volatile private var backoffMs = MIN_BACKOFF_MS
        @Volatile private var keepaliveS = KEEPALIVE_S
        /** Streams in a row that went silent instead of closing. */
        @Volatile private var silentDeaths = 0
        /** A permit ends the wait before the next attempt. */
        private val wake = Semaphore(0)

        fun overdueAt() = lastHeard + (keepaliveS + GRACE_S) * 1000L

        fun close() {
            closed = true
            disconnect()
            wake.release()
        }

        /** Try again now if waiting between attempts; leave a live stream alone. */
        fun retryNow() {
            backoffMs = MIN_BACKOFF_MS
            if (conn == null) wake.release()
        }

        fun networkChanged() {
            // The old network's NAT says nothing about the new one's.
            silentDeaths = 0
            keepaliveS = KEEPALIVE_S
            backoffMs = MIN_BACKOFF_MS
            disconnect()
            wake.release()
        }

        fun overdue() {
            Log.i(TAG, "stream ${relay.baseUrl} overdue — reconnecting")
            lastHeard = SystemClock.elapsedRealtime()
            if (streaming) diedSilently()
            disconnect()
            wake.release()
        }

        /**
         * Something on this network (usually a router's NAT) forgets an idle
         * connection sooner than [KEEPALIVE_S]. Pay for a shorter interval
         * rather than find every dead stream minutes late.
         */
        private fun diedSilently() {
            if (++silentDeaths < 2 || keepaliveS == SHORT_KEEPALIVE_S) return
            keepaliveS = SHORT_KEEPALIVE_S
            Log.i(TAG, "idle streams die on this network — keepalive ${keepaliveS}s")
        }

        private fun disconnect() {
            try { conn?.disconnect() } catch (_: Exception) {}
        }

        private fun heard() {
            lastHeard = SystemClock.elapsedRealtime()
            armWatchdog()
        }

        override fun run() {
            while (!closed) {
                wake.drainPermits()
                if (closed) return // its permit may be the one just drained
                if (!online()) {
                    wake.acquireUninterruptibly() // until the network is back
                    continue
                }
                heard()
                val started = SystemClock.elapsedRealtime()
                try {
                    readStream()
                } catch (e: Exception) {
                    if (streaming && e is SocketTimeoutException) diedSilently()
                    Log.i(TAG, "stream ${relay.baseUrl} ended: ${e.javaClass.simpleName} ${e.message ?: ""}")
                } finally {
                    // Full teardown: never leave a half-open stream behind.
                    disconnect()
                    conn = null
                    streaming = false
                }
                if (closed) return
                if (SystemClock.elapsedRealtime() - started > 60_000) backoffMs = MIN_BACKOFF_MS
                if (!wake.tryAcquire(backoffMs, TimeUnit.MILLISECONDS)) {
                    backoffMs = (backoffMs * 2).coerceAtMost(MAX_BACKOFF_MS)
                }
            }
        }

        private fun readStream() {
            // `epoch` lets a restarted relay (ids begin again at 1) ignore
            // a `since` that belongs to its previous run.
            val epoch = epoch(relay.baseUrl)
            val query = "since=${lastId(relay.baseUrl)}&keepalive=$keepaliveS" +
                if (epoch.isEmpty()) "" else "&epoch=$epoch"
            val c = (URL("${relay.baseUrl}/v1/phone/stream?$query").openConnection() as HttpURLConnection).apply {
                connectTimeout = 15_000
                // Behind the watchdog, which also works while the CPU sleeps.
                readTimeout = (keepaliveS + 2 * GRACE_S) * 1000
                useCaches = false
                // Default HttpURLConnection asks for gzip and inflates it.
                // A gzip window holds these small NDJSON lines until it
                // fills, so an alert does not surface when it is sent.
                setRequestProperty("Accept-Encoding", "identity")
                setRequestProperty("Authorization", "Bearer ${relay.secret}")
                setRequestProperty("Accept", "application/x-ndjson")
            }
            conn = c
            val code = c.responseCode
            // Superseded while connecting (e.g. a reconfigure raced a
            // boot/package-replaced start): leave it to the new reader.
            if (closed) return
            if (code != 200) {
                Log.w(TAG, "relay ${relay.baseUrl} answered HTTP $code")
                return
            }
            Log.i(TAG, "stream open ${relay.baseUrl} $query")
            streaming = true
            BufferedReader(InputStreamReader(c.inputStream, Charsets.UTF_8)).use { reader ->
                while (!closed) {
                    val line = reader.readLine() ?: break
                    if (closed) break // never post from a stale reader
                    heard()
                    if ("\"keepalive\"" in line) silentDeaths = 0
                    handleLine(relay, line)
                }
            }
        }
    }

    private fun handleLine(relay: Relay, line: String) {
        if (line.isBlank()) return
        val event = try { JSONObject(line) } catch (_: Exception) { return }
        if (event.optString("type") == "presence") {
            // Always the first line. A new epoch means a new relay process
            // whose ids restart at 1: forget the old position before the
            // replay that follows.
            val epoch = event.optString("epoch")
            if (epoch.isNotEmpty() && epoch != epoch(relay.baseUrl)) {
                prefs(this).edit()
                    .putString("epoch:${relay.baseUrl}", epoch)
                    .putLong("since:${relay.baseUrl}", 0)
                    .apply()
                Log.i(TAG, "relay epoch $epoch — position reset")
            }
            return
        }
        if (event.optString("type") != "notify") return
        val id = event.optLong("id", 0)
        if (id <= lastId(relay.baseUrl)) return
        setLastId(relay.baseUrl, id)
        val machine = event.optString("machine")
        val workspace = event.optString("workspace_id")
        val conv = event.optString("conv")
        val waiting = event.optString("kind") == "agent_waiting"
        val name = workspaceName(this, machine, workspace)
        Log.i(TAG, "notify id=$id kind=${event.optString("kind")} workspace=$workspace")
        post(machine, workspace, conv, name, waiting)
    }

    private fun post(machine: String, workspace: String, conv: String, name: String, waiting: Boolean) {
        val link = Uri.Builder().scheme("gaviero-remote").authority("open")
            .appendQueryParameter("host", machine)
            .appendQueryParameter("workspace", workspace)
            .appendQueryParameter("conv", conv)
            .build()
        val tap = PendingIntent.getActivity(
            this,
            (machine + workspace + conv).hashCode(),
            Intent(Intent.ACTION_VIEW, link).setPackage(packageName).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val n = Notification.Builder(this, if (waiting) CHANNEL_WAITING else CHANNEL_FINISHED)
            .setContentTitle(if (waiting) "$name · Agent needs you" else "$name · Agent finished")
            .setContentText(machine)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setAutoCancel(true)
            .setContentIntent(tap)
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .build()
        // One notification per conversation: a newer event replaces it.
        getSystemService(NotificationManager::class.java)
            .notify("$machine|$workspace|$conv", if (waiting) 2 else 1, n)
    }

    private fun lastId(baseUrl: String): Long =
        prefs(this).getLong("since:$baseUrl", 0)

    private fun epoch(baseUrl: String): String =
        prefs(this).getString("epoch:$baseUrl", "") ?: ""

    private fun setLastId(baseUrl: String, id: Long) {
        prefs(this).edit().putLong("since:$baseUrl", id).apply()
    }

    data class Relay(val baseUrl: String, val secret: String)

    companion object {
        const val TAG = "GavieroRelay"
        /**
         * Seconds between keepalive lines. The shortest idle timeouts measured
         * on mobile carriers are 240-255 s, so this is the longest safe value.
         */
        private const val KEEPALIVE_S = 210
        private const val SHORT_KEEPALIVE_S = 60
        /** How late a line may be before its stream counts as dead. */
        private const val GRACE_S = 30
        private const val MIN_BACKOFF_MS = 2_000L
        private const val MAX_BACKOFF_MS = 60_000L
        private const val RECONNECT_WAKE_MS = 10_000L
        private const val ACTION_WATCHDOG = "dev.gaviero.gaviero_remote.RELAY_WATCHDOG"
        private const val CHANNEL_SERVICE = "gaviero_relay_service_v2"
        /**
         * Alerts are split across two channels so Android can give each its
         * own sound (sound is a per-channel setting). The Flutter side
         * (`AlertChannel` in notifications.dart) uses the same ids and names.
         */
        const val CHANNEL_WAITING = "gaviero_agent_waiting"
        const val CHANNEL_FINISHED = "gaviero_turn_finished"
        /** Channel ids from before the split. */
        private val LEGACY_CHANNELS = listOf("gaviero_relay_alerts", "gaviero_agent")
        private const val ID_ONGOING = 7301
        private const val PREFS = "gaviero_relay"
        const val KEY_CONFIG = "config"

        fun prefs(ctx: Context) = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

        /**
         * Create both alert channels (a no-op for one that exists: the user's
         * sound and importance choices are kept) and drop the legacy ones.
         */
        fun ensureAlertChannels(ctx: Context) {
            val nm = ctx.getSystemService(NotificationManager::class.java)
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_WAITING, "Agent needs you", NotificationManager.IMPORTANCE_HIGH)
                    .apply {
                        description = "The agent is waiting for a permission or an answer"
                        enableVibration(true)
                    },
            )
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_FINISHED, "Turn finished", NotificationManager.IMPORTANCE_HIGH)
                    .apply {
                        description = "An agent turn ended; its changes may need review"
                        enableVibration(true)
                    },
            )
            for (id in LEGACY_CHANNELS) nm.deleteNotificationChannel(id)
        }

        /** Persist the config and (re)start or stop the service. */
        fun apply(ctx: Context, configJson: String) {
            prefs(ctx).edit().putString(KEY_CONFIG, configJson).apply()
            val intent = Intent(ctx, RelayAlertService::class.java)
            if (loadRelays(ctx).isEmpty()) ctx.stopService(intent) else ctx.startForegroundService(intent)
        }

        fun loadRelays(ctx: Context): List<Relay> {
            val raw = prefs(ctx).getString(KEY_CONFIG, null) ?: return emptyList()
            return try {
                val arr = JSONObject(raw).optJSONArray("relays") ?: return emptyList()
                (0 until arr.length()).mapNotNull { i ->
                    val o = arr.getJSONObject(i)
                    val base = o.optString("base_url").trimEnd('/')
                    val secret = o.optString("secret")
                    if (base.isEmpty() || secret.isEmpty()) null else Relay(base, secret)
                }
            } catch (_: Exception) {
                emptyList()
            }
        }

        fun workspaceName(ctx: Context, machine: String, workspace: String): String {
            val raw = prefs(ctx).getString(KEY_CONFIG, null) ?: return workspace
            return try {
                JSONObject(raw).optJSONObject("names")?.optString("$machine|$workspace")
                    ?.takeIf { it.isNotEmpty() } ?: workspace
            } catch (_: Exception) {
                workspace
            }
        }
    }
}
