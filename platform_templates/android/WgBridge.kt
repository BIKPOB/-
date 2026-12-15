package app.quietvpn.quiet_vpn

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.EventChannel
import org.amnezia.awg.backend.GoBackend
import org.amnezia.awg.backend.Tunnel
import org.amnezia.awg.config.Config
import java.io.ByteArrayInputStream
import java.util.concurrent.Executors

interface WgDriver {
    fun start(config: Config, handshake: () -> Unit)
    fun stop()
    fun reconfigure(config: Config) { throw UnsupportedOperationException("In-place reconfiguration is unavailable") }
    fun traffic(): Map<String, Long>? = null
}

class NativeWgDriver(context: Context, disconnected: () -> Unit) : WgDriver {
    private val backend = GoBackend(context)
    private val tunnel = object : Tunnel {
        override fun getName() = "quietvpn"
        override fun onStateChange(value: Tunnel.State) {
            if (value == Tunnel.State.DOWN) disconnected()
        }
    }
    override fun start(config: Config, handshake: () -> Unit) {
        backend.setStatusCallback { connected -> if (connected) handshake() }
        backend.setState(tunnel, Tunnel.State.UP, config)
    }
    override fun reconfigure(config: Config) {
        check(backend.getState(tunnel) == Tunnel.State.UP) { "Tunnel is not active" }
        backend.setConfig(tunnel, config)
    }
    override fun traffic(): Map<String, Long> {
        val stats = backend.getStatistics(tunnel)
        return mapOf("received" to stats.totalRx(), "sent" to stats.totalTx())
    }
    override fun stop() {
        backend.setStatusCallback(null)
        check(backend.setState(tunnel, Tunnel.State.DOWN, null) == Tunnel.State.DOWN)
    }
}

/** All state and event delivery are serialized on the Android main thread. */
class WgController(private val context: Context,
    private val factory: (Context, () -> Unit) -> WgDriver = { c, down -> NativeWgDriver(c, down) }) {
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private var driver: WgDriver? = null
    private var generation = 0
    @Volatile private var driverGeneration = 0
    private var needsStop = false
    private var stopping = false
    private var reconfigureGeneration = 0
    var sink: EventChannel.EventSink? = null
    var state = "disconnected"
        private set
    private val notification = TrafficNotification(context)
    private val speedTick = object : Runnable {
        override fun run() {
            if (state != "connected" || stopping) return
            val token = generation
            worker.execute {
                val counters = try { driver?.traffic() } catch (_: Exception) { null } catch (_: LinkageError) { null }
                main.post {
                    if (token == generation && state == "connected" && !stopping) {
                        notification.update(counters)
                        main.postDelayed(this, 1000)
                    }
                }
            }
        }
    }
    private fun emit(value: String) {
        state = value
        main.removeCallbacks(speedTick)
        notification.reset()
        if (value == "connected") main.post(speedTick)
        sink?.success(value)
    }
    fun connect(profile: String, result: MethodChannel.Result) {
        if (needsStop || stopping || state == "connecting") {
            result.error("BUSY", "Сначала отключите VPN", null); return
        }
        val token = ++generation
        needsStop = true
        emit("connecting")
        worker.execute {
            try {
                val routedProfile = BypassApps.wireGuardProfile(profile, BypassApps.selected(context))
                val config = Config.parse(ByteArrayInputStream(routedProfile.toByteArray(Charsets.UTF_8)))
                val engine = driver ?: factory(context) {
                    val ended = driverGeneration
                    main.post { if (generation == ended && !stopping) { generation++; needsStop = false; emit("disconnected") } }
                }.also { driver = it }
                driverGeneration = token
                engine.start(config) {
                    main.post { if (generation == token && !stopping && state == "connecting") emit("connected") }
                }
                main.post { result.success(null) }
            } catch (_: LinkageError) {
                failed(token, result, "WG_LIBRARY", "VPN-библиотека несовместима с устройством. Обновите приложение.")
            } catch (_: Exception) {
                failed(token, result, "WG_START", "Не удалось запустить VPN. Проверьте конфигурацию и разрешение Android.")
            }
        }
    }
    private fun failed(token: Int, result: MethodChannel.Result, code: String, message: String) {
        var cleaned = false
        try {
            driver?.stop()
            context.stopService(Intent(context, GoBackend.VpnService::class.java))
            cleaned = true
        } catch (_: Exception) { } catch (_: LinkageError) { }
        main.post {
            if (generation == token && !stopping) { needsStop = !cleaned; emit("error") }
            result.error(code, message, null)
        }
    }
    fun reconfigure(profile: String, result: MethodChannel.Result) {
        if (state != "connected" || !needsStop || stopping) {
            result.error("NOT_CONNECTED", "Для смены профиля нужен активный WireGuard-туннель", null)
            return
        }
        val token = ++reconfigureGeneration
        worker.execute {
            try {
                val routedProfile = BypassApps.wireGuardProfile(profile, BypassApps.selected(context))
                val config = Config.parse(ByteArrayInputStream(routedProfile.toByteArray(Charsets.UTF_8)))
                val active = driver ?: throw IllegalStateException("WireGuard backend is unavailable")
                active.reconfigure(config)
                main.post {
                    if (token == reconfigureGeneration && !stopping && state == "connected") {
                        notification.update(active.traffic())
                        result.success(null)
                    } else result.error("CANCELLED", "Смена профиля отменена", null)
                }
            } catch (_: LinkageError) {
                main.post { if (token == reconfigureGeneration) result.error("WG_RECONFIGURE", "Ошибка нативного движка при смене профиля", null) }
            } catch (error: Exception) {
                val detail = error.message.orEmpty()
                val message = if (detail.contains("could not be restored", ignoreCase = true)) {
                    "Откат WireGuard/AWG не подтверждён. Состояние туннеля требует проверки."
                } else {
                    "Движок отклонил новый профиль; прежняя конфигурация должна остаться активной."
                }
                main.post { if (token == reconfigureGeneration) result.error("WG_RECONFIGURE", message, null) }
            }
        }
    }
    fun stop(result: MethodChannel.Result) {
        generation++
        stopping = true
        worker.execute {
            try {
                driver?.stop()
                context.stopService(Intent(context, GoBackend.VpnService::class.java))
                main.post { stopping = false; needsStop = false; emit("disconnected"); result.success(null) }
            } catch (_: LinkageError) {
                main.post { stopping = false; result.error("WG_STOP", "Ошибка VPN-библиотеки при отключении", null) }
            } catch (_: Exception) {
                main.post { stopping = false; result.error("WG_STOP", "Отключение не подтверждено", null) }
            }
        }
    }
    fun traffic(result: MethodChannel.Result) {
        if (state != "connected" || stopping) { result.success(null); return }
        val token = generation
        worker.execute {
            val value = try { driver?.traffic() } catch (_: Exception) { null } catch (_: LinkageError) { null }
            main.post { result.success(if (generation == token && !stopping) value else null) }
        }
    }
    fun closeForTest() { main.removeCallbacks(speedTick); worker.shutdownNow() }
}

object WgSession {
    private var controller: WgController? = null
    var sink: EventChannel.EventSink? = null
        set(value) { field = value; controller?.sink = value }
    val state: String get() = controller?.state ?: "disconnected"
    fun get(context: Context): WgController = controller ?: WgController(context.applicationContext).also {
        it.sink = sink; controller = it
    }
}

class WgBridge(private val activity: Activity) {
    private var pending: MethodChannel.Result? = null
    private var profile: String? = null
    fun handle(call: io.flutter.plugin.common.MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "stage" -> result.success(WgSession.state)
                "traffic" -> WgSession.get(activity).traffic(result)
                "stop" -> WgSession.get(activity).stop(result)
                "reconfigure" -> {
                    val text = call.argument<String>("profile")
                    if (text == null || text.toByteArray(Charsets.UTF_8).size > 131072) {
                        result.error("PROFILE", "Некорректный профиль", null); return
                    }
                    WgSession.get(activity).reconfigure(text, result)
                }
                "start" -> {
                    if (pending != null) { result.error("BUSY", "Ожидается разрешение VPN", null); return }
                    val text = call.argument<String>("profile")
                    if (text == null || text.toByteArray(Charsets.UTF_8).size > 131072) {
                        result.error("PROFILE", "Некорректный профиль", null); return
                    }
                    val permission = VpnService.prepare(activity)
                    if (permission == null) WgSession.get(activity).connect(text, result)
                    else { pending = result; profile = text; activity.startActivityForResult(permission, 41) }
                }
                else -> result.notImplemented()
            }
        } catch (_: Exception) {
            pending = null; profile = null
            result.error("VPN_PERMISSION", "Android не разрешил запуск VPN. Проверьте настройки другого VPN.", null)
        }
    }
    fun permissionResult(code: Int) {
        val result = pending ?: return
        val text = profile ?: return
        pending = null; profile = null
        if (code == Activity.RESULT_OK) WgSession.get(activity).connect(text, result)
        else result.error("DENIED", "Разрешение VPN отклонено", null)
    }
    fun detach() {
        pending?.error("CANCELLED", "Запрос разрешения прерван. Повторите подключение.", null)
        pending = null; profile = null
    }
}
