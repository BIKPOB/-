import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import '../core/models.dart';
import '../core/profile_policy.dart';
import 'windows_catalog_cache.dart';
import 'catalog_download.dart';

class PublicCatalogResult {
  const PublicCatalogResult(this.servers, this.bundled, this.skipped, {this.status = ''});
  final List<VpnServer> servers;
  final bool bundled;
  final int skipped;
  final String status;
}

class PublicCatalog {
  PublicCatalog({Future<PublicCatalogResult> Function()? refresh,
    Future<PublicCatalogResult> Function()? recoveryRefresh})
      : _refreshOverride = refresh, _recoveryRefreshOverride = recoveryRefresh;
  static final shared = PublicCatalog();
  static const recoverySource = 'igareck RU Mobile whitelist';
  static const recoveryAsset = 'assets/public-recovery.txt';
  static const recoveryUrl = 'https://raw.githubusercontent.com/igareck/vpn-configs-for-russia/main/Vless-Reality-White-Lists-Rus-Mobile.txt';
  final Future<PublicCatalogResult> Function()? _recoveryRefreshOverride;
  Future<void>? _pendingRecovery;
  DateTime? _recoveryAttempt;
  /// Refresh the small recovery feed in the background, never in the search path.
  Future<void> refreshRecovery() {
    if (_pendingRecovery != null) return _pendingRecovery!;
    final age = _recoveryAttempt == null ? null : DateTime.now().difference(_recoveryAttempt!);
    if (age != null && !age.isNegative && age < const Duration(minutes:30)) return Future.value();
    _recoveryAttempt = DateTime.now();
    return _pendingRecovery = (() async {
      final fresh = await (_recoveryRefreshOverride?.call() ??
          _loadSource(recoveryUrl,recoveryAsset,recoverySource,'14.11.2026'));
      if (fresh.servers.isEmpty) return;
      final previous = await local();
      // Do not replace newer memory data with a bundled fallback after a failed cache write.
      if (fresh.bundled && previous.servers.any((s)=>s.source==recoverySource)) return;
      _recent = PublicCatalogResult(diverse([...fresh.servers,
          ...previous.servers.where((s)=>s.source!=recoverySource)]),
        fresh.bundled || previous.bundled, fresh.skipped + previous.skipped,
        status:'${fresh.status}\n${previous.status}');
    })().whenComplete(() { _pendingRecovery = null; });
  }
  final Future<PublicCatalogResult> Function()? _refreshOverride;
  static const _cache = MethodChannel('quietvpn/catalog-cache');
  static const source = 'Au1rxx/free-vpn-subscriptions';
  static const maxBytes = 2 * 1024 * 1024;
  static const urls = [
    'https://raw.githubusercontent.com/Au1rxx/free-vpn-subscriptions/main/output/v2ray-base64.txt',
  ];
  /// Additional public feeds: discovery only, NEVER trusted VPN availability.
  /// Cached copies allow quick AI searches with no network subscription wait.
  /// Source contents are capped and validated exactly like existing feeds.
  static const additionalSources = <String,String>{
    'vair/VLESS alive':
      'https://raw.githubusercontent.com/lm705/vair/main/vless_alive.txt',
    'barry-far/VLESS':
      'https://raw.githubusercontent.com/barry-far/V2ray-Config/main/Splitted-By-Protocol/vless.txt',
    'barry-far/Shadowsocks':
      'https://raw.githubusercontent.com/barry-far/V2ray-Config/main/Splitted-By-Protocol/ss.txt',
    // Maintained base64 subscriptions (VLESS-only and Shadowsocks-only).
    'imnocrew · VLESS top 100':
      'https://raw.githubusercontent.com/imnocrew/vpn-configs/master/top100-vless.txt',
    'imnocrew · Shadowsocks top 200':
      'https://raw.githubusercontent.com/imnocrew/vpn-configs/master/top200-ss.txt',
    // Publisher reports frequent regional checks; only supported protocols
    // survive the strict parser. VMess/Trojan/Hysteria2 are deliberately skipped.
    'Splate · VLESS':
      'https://raw.githubusercontent.com/splatedk-web/vless-splate-configs-country/main/subscriptions/only_vless.txt',
    'Splate · mobile whitelist':
      'https://raw.githubusercontent.com/splatedk-web/vless-splate-configs-country/main/subscriptions/whitelist.txt',
  };
  /// Texts above this size are parsed in a short-lived isolate: a full refresh
  /// parses hundreds of kilobytes per source, which used to run on the UI isolate.
  static const isolateThreshold = 64 * 1024;
  /// Same result as [parse]. Errors, including FormatException, propagate unchanged.
  static Future<PublicCatalogResult> parseAsync(String text, {bool bundled = false, String sourceName = source}) {
    if (text.length < isolateThreshold) {
      try { return Future.value(parse(text, bundled: bundled, sourceName: sourceName)); }
      catch (error, stack) { return Future.error(error, stack); }
    }
    return Isolate.run(() => parse(text, bundled: bundled, sourceName: sourceName));
  }

  static PublicCatalogResult parse(String text, {bool bundled = false, String sourceName = source}) {
    if (utf8.encode(text).length > maxBytes) throw const FormatException('Каталог слишком большой');
    text = text.trim();
    if (!text.contains('://')) {
      text = utf8.decode(base64.decode(base64.normalize(text.replaceAll(RegExp(r'\s'), ''))));
    }
    final servers = <VpnServer>[];
    final seen = <String>{};
    // Preserve every distinct valid public profile within maxBytes. A former
    // 300-per-protocol/source cap silently hid potentially working servers.
    var skipped = 0;
    for (final line in const LineSplitter().convert(text)) {
      final value = line.trim();
      if (!value.startsWith('vless://') && !value.startsWith('ss://') && !value.startsWith('wireguard://')) continue;
      try {
        if (Uri.decodeFull(value).toLowerCase().contains('proton')) { skipped++; continue; }
        // Ignore advertising fragments when identifying duplicate profiles.
        final parsed = ProfilePolicy.parse(value.split('#').first);
        if (!publicHost(parsed.host)) { skipped++; continue; }
        final id = sha256.convert(utf8.encode(parsed.text)).toString();
        if (!seen.add(id)) continue;
        servers.add(VpnServer(id: 'public-$id', name: '${parsed.protocol == 'wireguard' ? 'WireGuard' : parsed.protocol == 'vless' ? 'VLESS' : 'Shadowsocks'} · ${parsed.host}:${parsed.port} · ${id.substring(0, 4)}',
          country: 'Публичный сервер', countryCode: '--', host: parsed.host, port: parsed.port,
          transport: parsed.transport, profile: parsed.text, source: sourceName, protocol: parsed.protocol));
      } on FormatException { skipped++; }
      on ArgumentError { skipped++; }
    }
    if (servers.isEmpty) throw const FormatException('В источнике нет совместимых серверов');
    return PublicCatalogResult(servers, bundled, skipped);
  }

  static bool publicHost(String host) {
    final lower = host.toLowerCase();
    if (lower == 'localhost' || lower.endsWith('.localhost') || lower.endsWith('.local') || !lower.contains('.') && !lower.contains(':')) return false;
    final ip = InternetAddress.tryParse(host);
    if (ip == null) return true;
    final b = ip.rawAddress;
    if (ip.type == InternetAddressType.IPv6) {
      // Accept global unicast only; reject local and IPv4-mapped addresses.
      return (b[0] & 0xe0) == 0x20;
    }
    return !(b[0] == 0 || b[0] == 10 || b[0] == 127 || b[0] >= 224 ||
      b[0] == 169 && b[1] == 254 || b[0] == 172 && b[1] >= 16 && b[1] <= 31 ||
      b[0] == 192 && b[1] == 168 || b[0] == 100 && b[1] >= 64 && b[1] <= 127);
  }

  /// Restored source families. Keep the original source label separately for
  /// diagnostics and provenance; these are discovery groups, not trust ratings.
  static String sourceGroup(VpnServer server) {
    final sourceName = server.source;
    if (sourceName == recoverySource || sourceName == 'igareck RU Mobile-150') {
      return 'RU Mobile whitelist';
    }
    if (sourceName == 'igareck RU VLESS') return 'igareck · VLESS';
    if (sourceName == 'igareck RU Shadowsocks') return 'igareck · Shadowsocks';
    if (sourceName == '0xRadikal/Free-v2ray-Configs verified') return '0xRadikal · verified feed';
    if (sourceName == source || sourceName == 'assets/public-proxies.txt') return 'Au1rxx · general subscription';
    if (sourceName == 'NiREvil/vless' || sourceName == 'assets/public-wireguard.txt') {
      return server.protocol == 'wireguard' ? 'NiREvil · WireGuard' : 'NiREvil · VLESS';
    }
    if (sourceName == 'vair/VLESS alive') return 'vair · VLESS alive';
    if (sourceName == 'barry-far/VLESS') return 'barry-far · VLESS';
    if (sourceName == 'barry-far/Shadowsocks') return 'barry-far · Shadowsocks';
    if (sourceName == 'imnocrew · VLESS top 100') return 'imnocrew · VLESS';
    if (sourceName == 'imnocrew · Shadowsocks top 200') return 'imnocrew · Shadowsocks';
    if (sourceName == 'Splate · VLESS') return 'Splate · VLESS';
    if (sourceName == 'Splate · mobile whitelist') return 'Splate · mobile whitelist';
    return sourceName;
  }

  /// Round-robin sources; upstream 'verified' is never a local quality result.
  static List<VpnServer> diverse(List<VpnServer> input, {int? limit}) {
    final groups = <String, List<VpnServer>>{};
    for (final server in input) { groups.putIfAbsent(server.source, () => []).add(server); }
    final result = <VpnServer>[];
    final profiles = <String>{};
    var index = 0;
    while (groups.values.any((group) => index < group.length)) {
      for (final group in groups.values) {
        if (index >= group.length) continue;
        final server = group[index];
        if (!profiles.add(server.profile)) continue;
        result.add(server);
        if (limit != null && result.length >= limit) return result;
      }
      index++;
    }
    return result;
  }

  PublicCatalogResult? _recent;
  DateTime? _loadedAt;
  Future<PublicCatalogResult>? _pendingLoad;
  Future<PublicCatalogResult> load() {
    final age = _loadedAt == null ? null : DateTime.now().difference(_loadedAt!);
    if (_recent != null && age != null && !age.isNegative && age < const Duration(minutes: 5)) {
      return Future.value(_recent);
    }
    return _pendingLoad ??= (_refreshOverride?.call() ?? _refresh()).then((result) {
      _recent = result; _loadedAt = DateTime.now(); return result;
    }).whenComplete(() { _pendingLoad = null; });
  }
  /// Local snapshots only: quick connect must not wait for subscription servers.
  Future<PublicCatalogResult> local() async {
    if (_recent != null) return _recent!;
    final result = <VpnServer>[];
    // Sources are read and parsed concurrently, then appended in the original
    // order so that diverse() interleaves them exactly as before.
    final snapshotParts = await Future.wait([recoverySource, 'igareck RU Mobile-150', 'igareck RU VLESS', 'igareck RU Shadowsocks',
      '0xRadikal/Free-v2ray-Configs verified', source, 'NiREvil/vless',
      ...additionalSources.keys].map((name) async {
      try {
        final snapshots = Platform.isWindows ? await WindowsCatalogCache.read(name)
          : await _cache.invokeListMethod<dynamic>('read', {'source': name}) ?? [];
        for (final snapshot in snapshots) {
          try { return (await parseAsync(snapshot['text'] as String, sourceName: name)).servers; }
          catch (_) { /* Try the next saved snapshot. */ }
        }
      } catch (_) { /* Native cache is optional on other platforms. */ }
      return <VpnServer>[];
    }));
    for (final part in snapshotParts) { result.addAll(part); }
    final assetParts = await Future.wait([recoveryAsset, 'assets/public-proxies.txt', 'assets/public-wireguard.txt'].map((asset) async {
      try {
        return (await parseAsync(await rootBundle.loadString(asset), bundled: true,
          sourceName: asset == recoveryAsset ? recoverySource
            : asset == 'assets/public-proxies.txt' ? source
            : 'NiREvil/vless')).servers;
      } catch (_) { return <VpnServer>[]; }
    }));
    for (final part in assetParts) { result.addAll(part); }
    return PublicCatalogResult(diverse(result), true, 0, status: 'Локальные снимки и встроенная база; без ожидания загрузки');
  }
  Future<PublicCatalogResult> _refresh() async {
    final parts = await Future.wait([
      _loadSource(recoveryUrl,recoveryAsset,recoverySource,'14.11.2026'),
      _loadSource('https://raw.githubusercontent.com/igareck/vpn-configs-for-russia/main/BLACK_VLESS_RUS_mobile.txt',
        null, 'igareck RU Mobile-150', ''),
      _loadSource('https://raw.githubusercontent.com/igareck/vpn-configs-for-russia/main/BLACK_VLESS_RUS.txt',
        null, 'igareck RU VLESS', ''),
      _loadSource('https://raw.githubusercontent.com/igareck/vpn-configs-for-russia/main/BLACK_SS_WEAK_DPI_RUS.txt',
        null, 'igareck RU Shadowsocks', ''),
      _loadSource('https://raw.githubusercontent.com/0xRadikal/Free-v2ray-Configs/main/verified/configs.txt',
        null, '0xRadikal/Free-v2ray-Configs verified', ''),
      _loadSource(urls.first, 'assets/public-proxies.txt', source, '10.10.2026'),
      _loadSource('https://raw.githubusercontent.com/NiREvil/vless/refs/heads/main/sub/v2rayng-wg.txt',
        'assets/public-wireguard.txt', 'NiREvil/vless', '11.10.2026'),
      ...additionalSources.entries.map((source) =>
        _loadSource(source.value, null, source.key, '')),
    ]);
    return PublicCatalogResult(diverse(parts.expand((p) => p.servers).toList()), parts.any((p) => p.bundled),
      parts.fold(0, (n, p) => n + p.skipped), status: parts.map((p) => p.status).join('\n'));
  }
  Future<PublicCatalogResult> _loadSource(String url, String? asset, String name, String date) async {
    var failure = 'ошибка загрузки';
    {

      try {
          // Each mirror is parsed once, off the UI isolate; the winner's result is reused.
          final parsedByText = <String, PublicCatalogResult>{};
          final downloaded = await CatalogDownload.load(url, (_) { }, maxBytes: maxBytes,
            validateAsync: (text) async { parsedByText[text] = await parseAsync(text, sourceName: name); });
          final text = downloaded.text;
          final parsed = parsedByText[text] ?? await parseAsync(text, sourceName: name);
          try {
            if (Platform.isWindows) { await WindowsCatalogCache.save(name, text); }
            else { await _cache.invokeMethod<void>('save', {'source': name, 'text': text}); }
          } catch (_) { }
          return PublicCatalogResult(parsed.servers, false, parsed.skipped, status: '$name: обновлено · ${Uri.parse(downloaded.address).host}');
      } on TimeoutException { failure = 'таймаут загрузки';
      } on SocketException { failure = 'ошибка сети/DNS';
      } on HttpException catch (error) { failure = error.message;
      } on FormatException { failure = 'некорректная база или нет совместимых профилей';
      } catch (error) { failure = 'ошибка загрузки (${error.runtimeType})';
      }
    }
    try {
      final snapshots = Platform.isWindows ? await WindowsCatalogCache.read(name)
        : await _cache.invokeListMethod<dynamic>('read', {'source': name}) ?? [];
      for (final snapshot in snapshots) {
        try {
          final text = snapshot['text'] as String;
          final parsed = await parseAsync(text, sourceName: name);
          final updated = DateTime.fromMillisecondsSinceEpoch((snapshot['updated'] as num).toInt()).toLocal();
          return PublicCatalogResult(parsed.servers, false, parsed.skipped,
            status: '$name: сохранённое обновление ${updated.toString().substring(0, 16)} · обновить не удалось: $failure');
        } catch (_) { /* Preserve the previous validated snapshot when a candidate is invalid. */ }
      }
    } catch (_) { /* Native cache is optional on other platforms. */ }
    if (asset == null) return PublicCatalogResult([], false, 0, status: '$name: $failure; сохранённой базы нет');
    try {
      final parsed = await parseAsync(await rootBundle.loadString(asset), bundled: true, sourceName: name);
      return PublicCatalogResult(parsed.servers, true, parsed.skipped, status: '$name: резервная база $date');
    } catch (_) {
      return PublicCatalogResult([], true, 0, status: '$name: нет совместимых конфигураций');
    }
  }
}
