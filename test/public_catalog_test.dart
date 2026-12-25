import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/data/public_catalog.dart';
import 'package:quiet_vpn/core/models.dart';
const uuid = '12345678-1234-1234-1234-123456789abc';
void main() {
  test('bundled recovery feed retains only valid supported candidates, never ping proofs', () {
    final text=File(PublicCatalog.recoveryAsset).readAsStringSync();
    final catalog=PublicCatalog.parse(text,sourceName:PublicCatalog.recoverySource);
    expect(catalog.servers,isNotEmpty);
    expect(catalog.servers.every((s)=>s.protocol=='vless'),isTrue);
    expect(catalog.servers.every((s)=>s.source==PublicCatalog.recoverySource),isTrue);
    expect(catalog.servers.every((s)=>s.profile.contains('security=reality') || s.profile.contains('security=tls')),isTrue);
    // ignore: avoid_print
    print('Bundled recovery VLESS candidates: ${catalog.servers.length}');
  });
  test('recovery refresh merges with shared local catalog without blocking local search', () async {
    final original=PublicCatalog.parse('vless://$uuid@old.example.com:443',sourceName:'old');
    final fresh=PublicCatalog.parse('vless://$uuid@fresh.example.com:443',sourceName:PublicCatalog.recoverySource);
    final gate=Completer<PublicCatalogResult>();
    var calls=0;
    final catalog=PublicCatalog(refresh:()async=>original,recoveryRefresh:(){calls++;return gate.future;});
    await catalog.load();
    final first=catalog.refreshRecovery(),second=catalog.refreshRecovery();
    expect((await catalog.local()).servers.single.host,'old.example.com');
    expect(calls,1);
    gate.complete(fresh);
    await first;await second;
    final merged=await catalog.local();
    expect(merged.servers.map((s)=>s.host),containsAll(['old.example.com','fresh.example.com']));
    await catalog.refreshRecovery();
    expect(calls,1);
  });
  test('valid feed updates replace retired recovery entries without removing other sources', () async {
    final old=PublicCatalog.parse('vless://$uuid@retired.example.com:443',sourceName:PublicCatalog.recoverySource);
    final other=PublicCatalog.parse('vless://$uuid@other.example.com:443',sourceName:'other');
    final fresh=PublicCatalog.parse('vless://$uuid@new.example.com:443',sourceName:PublicCatalog.recoverySource);
    final catalog=PublicCatalog(
      refresh:()async=>PublicCatalogResult([...old.servers,...other.servers],false,0),
      recoveryRefresh:()async=>fresh);
    await catalog.load();await catalog.refreshRecovery();
    expect((await catalog.local()).servers.map((s)=>s.host),['new.example.com','other.example.com']);
  });
  test('failed recovery download preserves an existing local catalog', () async {
    final original=PublicCatalog.parse('vless://$uuid@old.example.com:443');
    final catalog=PublicCatalog(refresh:()async=>original,
      recoveryRefresh:()async=>throw const SocketException('blocked source'));
    await catalog.load();
    await expectLater(catalog.refreshRecovery(),throwsA(isA<SocketException>()));
    expect((await catalog.local()).servers.single.host,'old.example.com');
  });
  test('additional sources are protocol-scoped, size-bounded and cacheable', () {
    final names=PublicCatalog.additionalSources.keys.toList();
    expect(names,contains('vair/VLESS alive'));
    expect(names,contains('barry-far/VLESS'));
    expect(names,contains('barry-far/Shadowsocks'));
    for (final url in PublicCatalog.additionalSources.values) {
      final parsed=Uri.parse(url);
      expect(parsed.scheme,'https');
      expect(parsed.host,'raw.githubusercontent.com');
      expect(parsed.pathSegments.any((segment) => segment == 'main' || segment == 'master'), isTrue);
    }
    final sample=PublicCatalog.parse('vless://$uuid@test.example.org:443',
        sourceName:'vair/VLESS alive');
    expect(sample.servers.single.source,'vair/VLESS alive');
    expect(sample.servers.single.protocol,'vless');
  });
  test('new maintained feeds are protocol-filtered and retain source provenance', () {
    const vless = 'vless://$uuid@vless.example.org:443?security=tls';
    const shadowsocks = 'ss://aes-256-gcm:secret@ss.example.org:443';
    final encodedVless = base64.encode(utf8.encode(vless));
    final encodedShadowsocks = base64.encode(utf8.encode(shadowsocks));
    final fromImnocrewVless = PublicCatalog.parse(encodedVless,
      sourceName: 'imnocrew · VLESS top 100');
    final fromImnocrewSs = PublicCatalog.parse(encodedShadowsocks,
      sourceName: 'imnocrew · Shadowsocks top 200');
    final fromSplate = PublicCatalog.parse(
      '#profile-title: public feed\n$vless\n$shadowsocks\nvmess://unsupported',
      sourceName: 'Splate · mobile whitelist');
    expect(fromImnocrewVless.servers.single.protocol, 'vless');
    expect(fromImnocrewSs.servers.single.protocol, 'shadowsocks');
    expect(fromSplate.servers.map((s) => s.protocol), ['vless', 'shadowsocks']);
    expect(fromSplate.skipped, 0); // unsupported URI schemes are ignored, not malformed profiles
    expect(PublicCatalog.sourceGroup(fromImnocrewVless.servers.single), 'imnocrew · VLESS');
    expect(PublicCatalog.sourceGroup(fromImnocrewSs.servers.single), 'imnocrew · Shadowsocks');
    expect(PublicCatalog.sourceGroup(fromSplate.servers.first), 'Splate · mobile whitelist');
    expect(PublicCatalog.additionalSources.keys, containsAll([
      'imnocrew · VLESS top 100', 'imnocrew · Shadowsocks top 200',
      'Splate · VLESS', 'Splate · mobile whitelist',
    ]));
  });

  test('foreground and background share refresh and reuse the fresh catalog', () async {
    var calls = 0;
    final response = Completer<PublicCatalogResult>();
    final catalog = PublicCatalog(refresh: () { calls++; return response.future; });
    final background = catalog.load(), foreground = catalog.load();
    expect(calls, 1);
    response.complete(const PublicCatalogResult([], false, 0));
    await background; await foreground; await catalog.load();
    expect(calls, 1);
  });
  test('source diversity survives a large first source and removes duplicates', () {
    final first = PublicCatalog.parse(List.generate(20, (i) =>
      'vless://$uuid@node$i.example.com:443').join('\n'), sourceName: 'first').servers;
    final second = PublicCatalog.parse('vless://$uuid@new.example.com:443\n'
      'vless://$uuid@node0.example.com:443', sourceName: 'second').servers;
    final result = PublicCatalog.diverse([...first, ...second], limit: 4);
    expect(result.length, 4);
    expect(result[1].source, 'second');
    expect(result.map((s) => s.profile).toSet().length, 4);
    expect(PublicCatalog.diverse([...first, ...second]).length, 21);
  });
  test('bundled WireGuard subscription yields native profiles', () {
    final result = PublicCatalog.parse(File('assets/public-wireguard.txt').readAsStringSync(), sourceName: 'NiREvil/vless');
    expect(result.servers, isNotEmpty);
    expect(result.servers.every((s) => s.protocol == 'wireguard' && s.transport == 'udp' && s.profile.startsWith('[Interface]')), true);
    expect(result.servers.every((s) => s.source == 'NiREvil/vless'), true);
    // ignore: avoid_print
    print('Compatible WireGuard profiles: ${result.servers.length}');
  });
  test('public subscription isolates invalid entries, deduplicates labels, supports base64', () {
    const lines = 'vless://$uuid@example.com:443#one\nvless://$uuid@example.com:443#two\n'
      'vless://broken@example.com:443\nss://aes-256-gcm:secret@example.org:443\n'
      'vless://$uuid@127.0.0.1:443\nvmess://unsupported';
    for (final input in [lines, base64.encode(utf8.encode(lines))]) {
      final result = PublicCatalog.parse(input);
      expect(result.servers.length, 2);
      expect(result.servers.map((s) => s.protocol), ['vless', 'shadowsocks']);
      expect(result.skipped, 2);
    }
  });
  test('malformed URI escapes cannot discard valid subscription peers', () {
    final result=PublicCatalog.parse('vless://$uuid@broken.example:443#%ZZ\n'
      'vless://$uuid@good.example:443?security=tls');
    expect(result.servers.single.host,'good.example');
    expect(result.skipped,1);
  });
  test('all valid profiles are retained without hidden 300-per-source truncation', () {
    final lines = List.generate(320, (i) => 'vless://$uuid@node$i.example.com:443');
    lines.add('ss://aes-256-gcm:secret@example.org:443');
    expect(PublicCatalog.parse(lines.join('\n')).servers.length, 321);
    for (final host in ['localhost', 'router.local', '10.1.2.3', '192.168.1.1', '169.254.1.2', '100.64.1.2', '::1', 'fc00::1', '::ffff:127.0.0.1']) {
      expect(PublicCatalog.publicHost(host), false, reason: host);
    }
    expect(() => PublicCatalog.parse('invalid'), throwsFormatException);
    expect(() => PublicCatalog.parse('a' * (PublicCatalog.maxBytes + 1)), throwsFormatException);
  });
  test('bundled snapshot provides both supported protocols without a network', () {
    final result = PublicCatalog.parse(File('assets/public-proxies.txt').readAsStringSync(), bundled: true);
    expect(result.bundled, true);
    expect(result.servers.where((s) => s.protocol == 'vless'), isNotEmpty);
    expect(result.servers.where((s) => s.protocol == 'shadowsocks'), isNotEmpty);
    // Counts only: never log credentials from a subscription.
    // ignore: avoid_print
    print('Bundled compatible: VLESS=${result.servers.where((s) => s.protocol == 'vless').length}, SS=${result.servers.where((s) => s.protocol == 'shadowsocks').length}');
  });

  test('restored source families remain in the local discovery catalogue', () {
    final names = [
      'igareck RU Mobile-150', 'igareck RU VLESS', 'igareck RU Shadowsocks',
      '0xRadikal/Free-v2ray-Configs verified', PublicCatalog.source,
      'NiREvil/vless', 'vair/VLESS alive', 'barry-far/VLESS',
      'barry-far/Shadowsocks',
    ];
    expect(PublicCatalog.additionalSources.keys, containsAll([
      'vair/VLESS alive', 'barry-far/VLESS', 'barry-far/Shadowsocks',
    ]));
    final groups = [
      'RU Mobile whitelist', 'igareck · VLESS', 'igareck · Shadowsocks',
      '0xRadikal · verified feed', 'Au1rxx · general subscription',
      'NiREvil · VLESS', 'NiREvil · WireGuard',
      'vair · VLESS alive', 'barry-far · VLESS', 'barry-far · Shadowsocks',
    ];
    expect(groups, containsAll([
      PublicCatalog.sourceGroup(VpnServer(id:'wg',name:'WG',country:'x',countryCode:'x',
        host:'node.example',port:51820,transport:'udp',profile:'[Interface]',source:'NiREvil/vless',protocol:'wireguard')),
      PublicCatalog.sourceGroup(VpnServer(id:'v',name:'V',country:'x',countryCode:'x',
        host:'node.example',port:443,transport:'tcp',profile:'vless://$uuid@node.example:443',source:'igareck RU VLESS',protocol:'vless')),
    ]));
    expect(names, contains(PublicCatalog.source));
    expect(PublicCatalog.sourceGroup(VpnServer(id:'bundled-ss',name:'SS',country:'x',countryCode:'x',
      host:'node.example',port:443,transport:'tcp',profile:'ss://secret@node.example:443',
      source:'assets/public-proxies.txt',protocol:'shadowsocks')), 'Au1rxx · general subscription');
    expect(PublicCatalog.sourceGroup(VpnServer(id:'bundled-wg',name:'WG',country:'x',countryCode:'x',
      host:'node.example',port:51820,transport:'udp',profile:'[Interface]',
      source:'assets/public-wireguard.txt',protocol:'wireguard')), 'NiREvil · WireGuard');
  });

}
