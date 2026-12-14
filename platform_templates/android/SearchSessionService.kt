package app.quietvpn.quiet_vpn

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import io.flutter.plugin.common.MethodChannel
import io.flutter.embedding.engine.FlutterEngineCache

/**
 * Holds the Flutter/UI process while the user has enabled Smart Idle or started
 * an explicit AI search. Idle monitoring does not acquire a CPU wake lock.
 */
class SearchSessionService : Service() {
    companion object {
        const val ACTION_START = "app.quietvpn.quiet_vpn.SEARCH_START"
        const val ACTION_CANCEL = "app.quietvpn.quiet_vpn.SEARCH_CANCEL"
        const val ACTION_SEARCH_STOP = "app.quietvpn.quiet_vpn.SEARCH_STOP"
        const val ACTION_IDLE_START = "app.quietvpn.quiet_vpn.IDLE_START"
        const val ACTION_IDLE_STOP = "app.quietvpn.quiet_vpn.IDLE_STOP"
        @Volatile private var requested = false
        @Volatile private var idleMonitoring = false
        fun markRequested() { requested = true }
        fun clearRequested() { requested = false }
        fun isRequested(): Boolean = requested
        fun keepsEngineAlive(): Boolean = requested || idleMonitoring
        private const val CHANNEL = "quietvpn_search"
        const val NOTIFICATION_ID = 8342
        const val QUICK_MAX_MS = 45_000L
        const val DEEP_MAX_MS = 12 * 60_000L + 30_000L
    }

    private val main = Handler(Looper.getMainLooper())
    private var cpuLock: PowerManager.WakeLock? = null
    private val expire = Runnable {
        requested = false
        releaseCpuLock()
        if (idleMonitoring) showIdleNotification() else stopSelf()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun releaseCpuLock() {
        if (cpuLock?.isHeld == true) cpuLock?.release()
        cpuLock = null
    }

    private fun ensureNotificationChannel() {
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(NotificationChannel(
            CHANNEL, "Quiet VPN · Фоновая работа", NotificationManager.IMPORTANCE_LOW))
    }

    private fun notification(title: String, body: String, actionLabel: String,
                             action: String, requestCode: Int, notifyDart: Boolean = false): Notification {
        val openApp = PendingIntent.getActivity(this, 0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val stopIntent = Intent(this, SearchSessionService::class.java).setAction(action)
            .putExtra("notifyDart", notifyDart)
        val stopPending = PendingIntent.getService(this, requestCode, stopIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_quiet)
            .setContentTitle(title)
            .setContentText(body)
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, actionLabel, stopPending)
            .setContentIntent(openApp)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .build()
    }

    private fun startForegroundCompat(notification: Notification) {
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(NOTIFICATION_ID, notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun showIdleNotification() {
        ensureNotificationChannel()
        startForegroundCompat(notification(
            "Quiet VPN · Умный простой",
            "Резервный сервер проверяется при отсутствии трафика VPN",
            "Выключить", ACTION_IDLE_STOP, 2, notifyDart = true))
    }

    private fun showSearchNotification(deep: Boolean) {
        ensureNotificationChannel()
        startForegroundCompat(notification(
            "Quiet VPN · ИИ-подбор",
            if (deep) "Идёт глубокая проверка серверов" else "Идёт быстрый подбор сервера",
            "Остановить", ACTION_CANCEL, 1))
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_CANCEL -> {
                val engine = FlutterEngineCache.getInstance().get(QuietVpnApplication.ENGINE_ID)
                if (engine != null) {
                    MethodChannel(engine.dartExecutor.binaryMessenger, "quietvpn/search-control")
                        .invokeMethod("cancel", null)
                }
                main.postDelayed({
                    requested = false
                    main.removeCallbacks(expire)
                    releaseCpuLock()
                    if (idleMonitoring) showIdleNotification() else stopSelf()
                }, 2500)
                return START_NOT_STICKY
            }
            ACTION_SEARCH_STOP -> {
                requested = false
                main.removeCallbacks(expire)
                releaseCpuLock()
                if (idleMonitoring) showIdleNotification() else stopSelf()
                return START_NOT_STICKY
            }
            ACTION_IDLE_START -> {
                idleMonitoring = true
                if (!requested) {
                    main.removeCallbacks(expire)
                    releaseCpuLock()
                    showIdleNotification()
                }
                return START_NOT_STICKY
            }
            ACTION_IDLE_STOP -> {
                if (intent.getBooleanExtra("notifyDart", false)) {
                    // Ask Dart to release a pending traffic gate first. Keep this
                    // foreground service alive until Dart sends ACTION_IDLE_STOP
                    // again without notifyDart after the VPN is safe to release.
                    val engine = FlutterEngineCache.getInstance().get(QuietVpnApplication.ENGINE_ID)
                    engine?.let {
                        MethodChannel(it.dartExecutor.binaryMessenger, "quietvpn/smart-idle-control")
                            .invokeMethod("disable", null)
                    }
                    return START_NOT_STICKY
                }
                idleMonitoring = false
                if (requested) {
                    showSearchNotification(false)
                } else {
                    stopForeground(STOP_FOREGROUND_REMOVE)
                    stopSelf()
                }
                return START_NOT_STICKY
            }
            ACTION_START -> {
                markRequested()
                val deep = intent.getBooleanExtra("deep", false)
                val maxMs = if (deep) DEEP_MAX_MS else QUICK_MAX_MS
                showSearchNotification(deep)
                main.removeCallbacks(expire)
                releaseCpuLock()
                cpuLock = (getSystemService(POWER_SERVICE) as PowerManager)
                    .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "quietvpn:ai-search")
                    .apply {
                        setReferenceCounted(false)
                        acquire(maxMs) // Bounded wake lock for explicit user-started search only.
                    }
                main.postDelayed(expire, maxMs)
                return START_NOT_STICKY
            }
            else -> {
                stopSelf()
                return START_NOT_STICKY
            }
        }
    }

    override fun onDestroy() {
        requested = false
        idleMonitoring = false
        main.removeCallbacks(expire)
        releaseCpuLock()
        super.onDestroy()
    }
}
