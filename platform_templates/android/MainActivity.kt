package app.quietvpn.quiet_vpn

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ResultReceiver
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    // Own the FlutterEngine in Application, not this disposable Activity.
    override fun provideFlutterEngine(context: Context): FlutterEngine =
        (application as QuietVpnApplication).engineForActivity()
    override fun shouldDestroyEngineWithHost(): Boolean = false

    private var browserResult: io.flutter.plugin.common.MethodChannel.Result? = null
    private lateinit var wg: WgBridge
    private val resolverWorker = java.util.concurrent.Executors.newFixedThreadPool(3)
    private val candidateWorker = java.util.concurrent.Executors.newSingleThreadExecutor()
    private val probeWorker = java.util.concurrent.Executors.newSingleThreadExecutor()
    override fun configureFlutterEngine(engine: io.flutter.embedding.engine.FlutterEngine) {
        super.configureFlutterEngine(engine)
        io.flutter.plugin.common.MethodChannel(engine.dartExecutor.binaryMessenger, "quietvpn/search-session")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "start" -> {
                            SearchSessionService.markRequested()
                            try {
                                val search = Intent(applicationContext, SearchSessionService::class.java)
                                    .setAction(SearchSessionService.ACTION_START)
                                    .putExtra("deep", call.argument<Boolean>("deep") == true)
                                androidx.core.content.ContextCompat.startForegroundService(applicationContext, search)
                                result.success(null)
                            } catch (e: Exception) {
                                SearchSessionService.clearRequested()
                                throw e
                            }
                        }
                        "stop" -> {
                            SearchSessionService.clearRequested()
                            applicationContext.startService(Intent(applicationContext, SearchSessionService::class.java)
                                .setAction(SearchSessionService.ACTION_SEARCH_STOP))
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("SEARCH_SESSION", "Не удалось запустить фоновый ИИ-подбор: ${e.javaClass.simpleName}", null)
                }
            }
        io.flutter.plugin.common.MethodChannel(engine.dartExecutor.binaryMessenger, "quietvpn/smart-idle")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "start" -> {
                            val intent = Intent(applicationContext, SearchSessionService::class.java)
                                .setAction(SearchSessionService.ACTION_IDLE_START)
                            androidx.core.content.ContextCompat.startForegroundService(applicationContext, intent)
                            result.success(null)
                        }
                        "stop" -> {
                            applicationContext.startService(Intent(applicationContext, SearchSessionService::class.java)
                                .setAction(SearchSessionService.ACTION_IDLE_STOP))
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("SMART_IDLE_SERVICE", "Не удалось изменить фоновый режим Smart Idle: ${e.javaClass.simpleName}", null)
                }
            }
        io.flutter.plugin.common.MethodChannel(engine.dartExecutor.binaryMessenger, "quietvpn/candidate-lab")
            .setMethodCallHandler { call, result ->
                val worker = if (call.method == "resolve") resolverWorker else candidateWorker
                worker.execute {
                    try {
                        when (call.method) {
                            "resolve" -> {
                                val cm = getSystemService(android.net.ConnectivityManager::class.java)
                                val (network, _) = BaseNetwork.select(cm)
                                val addresses = network.getAllByName(call.argument<String>("host") ?: "")
                                val address = addresses.firstOrNull { it is java.net.Inet4Address } ?: addresses.first()
                                runOnUiThread { result.success(address.hostAddress) }
                            }
                            "start", "reserveStart" -> {
                                val cm = getSystemService(android.net.ConnectivityManager::class.java)
                                val active = cm.activeNetwork?.let { cm.getNetworkCapabilities(it) }
                                if (call.method == "start") {
                                    check(active != null && !active.hasTransport(android.net.NetworkCapabilities.TRANSPORT_VPN))
                                } else {
                                    check(dev.amirzr.flutter_v2ray_client.v2ray.V2rayController.getConnectionState().name == "V2RAY_CONNECTED")
                                }
                                val (network, _) = BaseNetwork.select(cm)
                                dev.amirzr.flutter_v2ray_client.v2ray.core.QuietCandidateCore.start(applicationContext,
                                    network, call.argument<String>("config") ?: "")
                                runOnUiThread { result.success(null) }
                            }
                            "stop" -> {
                                dev.amirzr.flutter_v2ray_client.v2ray.core.QuietCandidateCore.stop()
                                runOnUiThread { result.success(null) }
                            }
                            else -> runOnUiThread { result.notImplemented() }
                        }
                    } catch (e: Exception) {
                        runOnUiThread { result.error("CANDIDATE_${e.javaClass.simpleName}", "Проверка кандидатов: ${e.javaClass.simpleName}", null) }
                    }
                }
            }
        io.flutter.plugin.common.MethodChannel(engine.dartExecutor.binaryMessenger, "quietvpn/quality-notification")
            .setMethodCallHandler { call, result ->
                if (call.method == "status") { result.success(VpnHealthMonitor.status(applicationContext)); return@setMethodCallHandler }
                if (call.method == "stop") { VpnHealthMonitor.stop(applicationContext); result.success(null); return@setMethodCallHandler }
                if (call.method == "reportDrop") { VpnHealthMonitor.reportDrop(applicationContext); result.success(null); return@setMethodCallHandler }
                if (call.method != "update") { result.notImplemented(); return@setMethodCallHandler }
                VpnHealthMonitor.configure(applicationContext, call.argument<Boolean>("active") == true,
                    call.argument<Number>("target")?.toLong() ?: 625000L)
                QualityNotification.update(applicationContext, call.argument<Boolean>("active") == true,
                    call.argument<Number>("speed")?.toLong() ?: 0L,
                    call.argument<Number>("target")?.toLong() ?: 0L)
                result.success(null)
            }
        io.flutter.plugin.common.MethodChannel(engine.dartExecutor.binaryMessenger, "quietvpn/diagnostics")
            .setMethodCallHandler { call, result ->
                if (call.method == "report") {
                    try { result.success(CrashDiagnostics.report(applicationContext)) }
                    catch (_: Exception) { result.error("diagnostics", "Диагностика недоступна", null) }
                } else result.notImplemented()
            }
        io.flutter.plugin.common.MethodChannel(engine.dartExecutor.binaryMessenger, "quietvpn/config-browser")
            .setMethodCallHandler { call, result ->
                if (call.method != "open") { result.notImplemented(); return@setMethodCallHandler }
                val source = call.argument<String>("source")
                if (source == null || !(ConfigBrowserPolicy.sources.containsKey(source) || source == "custom")) { result.error("source", "Неизвестный источник", null); return@setMethodCallHandler }
                if (browserResult != null) { result.error("busy", "Браузер уже открыт", null); return@setMethodCallHandler }
                browserResult = result
                try { startActivityForResult(Intent(this, ConfigBrowserActivity::class.java).putExtra("source", source).putExtra("url", call.argument<String>("url")), 77) }
                catch (_: Exception) { browserResult = null; result.error("browser", "Не удалось открыть браузер", null) }
            }
        io.flutter.plugin.common.MethodChannel(engine.dartExecutor.binaryMessenger, "quietvpn/xray-state")
            .setMethodCallHandler { call, result ->
                if (call.method == "preflightRouteSafe") {
                    val cm = getSystemService(android.net.ConnectivityManager::class.java)
                    val caps = cm.activeNetwork?.let { cm.getNetworkCapabilities(it) }
                    result.success(caps != null && !caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_VPN))
                } else if (call.method == "stage") {
                    val state = dev.amirzr.flutter_v2ray_client.v2ray.V2rayController.getConnectionState().name
                    result.success(state.removePrefix("V2RAY_"))
                } else if (call.method == "resolveEndpoint") {
                    val host = call.argument<String>("host") ?: ""
                    val port = call.argument<Int>("port") ?: 443
                    probeWorker.execute {
                        try {
                            val address = EndpointProbe.resolve(applicationContext, host, port)
                            runOnUiThread { result.success(address) }
                        } catch (e: BaseNetworkException) {
                            XrayDiagnostics.endpointReport = "Подготовка подключения остановлена: ${e.reason}; Xray не запускался"
                            runOnUiThread { result.error("BASE_NETWORK", e.reason, null) }
                        } catch (_: SecurityException) {
                            XrayDiagnostics.endpointReport = "Android запретил доступ к базовой сети; Xray не запускался"
                            runOnUiThread { result.error("BASE_NETWORK", "Android запретил доступ к базовой сети. Проверьте системные настройки VPN.", null) }
                        } catch (e: Exception) {
                            XrayDiagnostics.endpointReport = "Разрешение адреса VPN-сервера: ${e.javaClass.simpleName}; Xray не запускался"
                            runOnUiThread { result.error("ENDPOINT_DNS", "Не удалось разрешить адрес VPN-сервера (${e.javaClass.simpleName})", null) }
                        }
                    }
                } else if (call.method == "prepareDiagnostics") {
                    result.success(XrayDiagnostics.prepare(applicationContext))
                } else if (call.method == "tunnelProbe") {
                    probeWorker.execute {
                        val measured = TunnelProbe.measure(applicationContext, call.argument<Boolean>("quick") == true)
                        runOnUiThread { result.success(measured) }
                    }
                } else if (call.method == "probe") {
                    probeWorker.execute {
                        val delay = ProxyProbe.measure(applicationContext, call.argument<Boolean>("quick") == true).toMutableMap()
                        delay["detail"] = "${delay["detail"]}\n${XrayDiagnostics.report(applicationContext)}"
                        runOnUiThread { result.success(delay) }
                    }
                } else if (call.method == "cancelProbe") { ProxyProbe.cancel(); TunnelProbe.cancel(); XrayDiagnostics.stop(); result.success(null) }
                else result.notImplemented()
            }
        io.flutter.plugin.common.MethodChannel(engine.dartExecutor.binaryMessenger, "quietvpn/catalog-cache")
            .setMethodCallHandler { call, result ->
                if (call.method == "network" || call.method == "networkContext") {
                    val snapshot = NetworkSnapshot.read(applicationContext, call.argument<Boolean>("extended") == true)
                    result.success(if (call.method == "network") snapshot["type"] else snapshot)
                    return@setMethodCallHandler
                }
                val source = call.argument<String>("source")
                if (source == null || !CatalogCache.sources.containsKey(source)) {
                    result.error("source", "Неизвестная подписка", null)
                } else try {
                    when (call.method) {
                        "read" -> result.success(CatalogCache.read(applicationContext, source))
                        "save" -> {
                            CatalogCache.save(applicationContext, source, call.argument<String>("text") ?: "", true)
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (_: Exception) { result.error("cache", "Кэш недоступен", null) }
            }
        io.flutter.plugin.common.MethodChannel(engine.dartExecutor.binaryMessenger, "quietvpn/app-routing")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "list" -> result.success(BypassApps.list(applicationContext))
                        "selected" -> result.success(BypassApps.selected(applicationContext))
                        "save" -> {
                            val packages = call.argument<List<String>>("packages")
                                ?: throw IllegalArgumentException("Missing packages")
                            BypassApps.save(applicationContext, packages)
                            result.success(BypassApps.selected(applicationContext))
                        }
                        else -> result.notImplemented()
                    }
                } catch (_: Exception) { result.error("APP_ROUTING", "Не удалось прочитать или сохранить список приложений", null) }
            }
        io.flutter.plugin.common.MethodChannel(engine.dartExecutor.binaryMessenger, "quietvpn/native-handover")
            .setMethodCallHandler { call, result ->
                if (call.method != "switchXray") { result.notImplemented(); return@setMethodCallHandler }
                try {
                    val remark = call.argument<String>("remark") ?: "Quiet VPN"
                    val config = call.argument<String>("config") ?: throw IllegalArgumentException("Missing Xray config")
                    val blocked = ArrayList(call.argument<List<String>>("blocked_apps") ?: emptyList())
                    val bypass = call.argument<List<String>>("bypass_subnets")?.let { ArrayList(it) }
                    val next = dev.amirzr.flutter_v2ray_client.v2ray.utils.Utilities
                        .parseV2rayJsonFile(remark, config, blocked, bypass)
                        ?: throw IllegalArgumentException("Xray config rejected")
                    val receiver = object : ResultReceiver(Handler(Looper.getMainLooper())) {
                        override fun onReceiveResult(resultCode: Int, resultData: Bundle?) {
                            if (resultCode == 1) result.success(null)
                            else result.error("HANDOVER_FAILED",
                                "Новый Xray не запущен; прежний туннель сохранён или восстановлен", null)
                        }
                    }
                    val intent = Intent(applicationContext,
                        dev.amirzr.flutter_v2ray_client.v2ray.services.V2rayVPNService::class.java)
                        .putExtra("COMMAND",
                            dev.amirzr.flutter_v2ray_client.v2ray.utils.AppConfigs.V2RAY_SERVICE_COMMANDS.SWITCH_SERVICE)
                        .putExtra("V2RAY_CONFIG", next)
                        .putExtra("quietResultReceiver", receiver)
                    applicationContext.startService(intent)
                } catch (e: Exception) {
                    result.error("HANDOVER_START",
                        "Не удалось передать конфигурацию в действующий VPN-туннель: ${e.javaClass.simpleName}", null)
                }
            }
        NetworkBaselineStore.schedule(applicationContext)
        io.flutter.plugin.common.MethodChannel(engine.dartExecutor.binaryMessenger, "quietvpn/baseline")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pause" -> {
                        val pause = call.arguments == true
                        NetworkBaselineStore.pause(pause)
                        if (pause) NetworkBaselineStore.whenIdle { runOnUiThread { result.success(null) } }
                        else result.success(null)
                    }
                    "tick" -> {
                        NetworkBaselineStore.request(applicationContext, call.argument<Boolean>("forSelection") == true) {
                            runOnUiThread { result.success(NetworkBaselineStore.read(applicationContext)) }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        wg = WgBridge(this)
        io.flutter.plugin.common.MethodChannel(engine.dartExecutor.binaryMessenger, "quietvpn/wg").setMethodCallHandler(wg::handle)
        io.flutter.plugin.common.EventChannel(engine.dartExecutor.binaryMessenger, "quietvpn/wg-events").setStreamHandler(object : io.flutter.plugin.common.EventChannel.StreamHandler {
            override fun onListen(args: Any?, sink: io.flutter.plugin.common.EventChannel.EventSink?) { WgSession.sink = sink; sink?.success(WgSession.state) }
            override fun onCancel(args: Any?) { WgSession.sink = null }
        })
        // Native channels are configured before Dart starts the first time.
        (application as QuietVpnApplication).startDartIfNeeded()
    }
    override fun cleanUpFlutterEngine(engine: io.flutter.embedding.engine.FlutterEngine) {
        browserResult?.error("cancelled", "Окно приложения пересоздано. Откройте источник повторно.", null); browserResult = null
        // A permission dialog is bound to this specific Activity. Cancel its
        // callback, but keep any already-running WireGuard tunnel intact.
        if (::wg.isInitialized) wg.detach()
        // Swiping the task away destroys this Activity, not the user's active
        // foreground search. Do not close its candidates or worker queues.
        if (!SearchSessionService.keepsEngineAlive()) {
            // The engine survives this Activity: keep its existing EventChannel
            // listener, or WireGuard status events are lost when the user returns.
            ProxyProbe.cancel(); probeWorker.shutdownNow()
            candidateWorker.execute { dev.amirzr.flutter_v2ray_client.v2ray.core.QuietCandidateCore.stop() }
            candidateWorker.shutdown()
            resolverWorker.shutdownNow()
        }
        super.cleanUpFlutterEngine(engine)
    }
    @Deprecated("Activity permission result contract")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == 77) {
            browserResult?.success(if (resultCode == RESULT_OK) data?.getStringExtra("profile") else null)
            browserResult = null
        }
        if (requestCode == 41) wg.permissionResult(resultCode)
        super.onActivityResult(requestCode, resultCode, data)
    }
}
