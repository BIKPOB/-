import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/data/catalog_download.dart';
import 'package:quiet_vpn/data/public_catalog.dart';

String catalogText(int count) => [
  for (var i = 0; i < count; i++)
    'vless://12345678-1234-1234-1234-123456789abc@8.8.${i ~/ 250}.${i % 250 + 1}:443#server-$i',
].join('\n');

void main() {
  test('small texts are parsed in place with the same result', () async {
    final text = catalogText(5);
    final sync = PublicCatalog.parse(text, sourceName: 'test');
    final viaIsolate = await PublicCatalog.parseAsync(text, sourceName: 'test');
    expect(viaIsolate.servers.map((s) => s.id), sync.servers.map((s) => s.id));
  });
  test('large texts parsed in an isolate give exactly the same servers', () async {
    final text = catalogText(2500);
    expect(text.length, greaterThan(PublicCatalog.isolateThreshold));
    final sync = PublicCatalog.parse(text, sourceName: 'test');
    final viaIsolate = await PublicCatalog.parseAsync(text, sourceName: 'test');
    expect(viaIsolate.servers.length, 2500);
    expect(viaIsolate.servers.map((s) => s.id).toList(), sync.servers.map((s) => s.id).toList());
    expect(viaIsolate.skipped, sync.skipped);
    expect(viaIsolate.servers.first.source, 'test');
  });
  test('a FormatException from the isolate keeps its type', () async {
    final garbage = '<html>${'denied ' * 20000}</html>';
    expect(garbage.length, greaterThan(PublicCatalog.isolateThreshold));
    await expectLater(PublicCatalog.parseAsync(garbage), throwsA(isA<FormatException>()));
    await expectLater(PublicCatalog.parseAsync('<html>denied</html>'), throwsA(isA<FormatException>()));
  });
  const profile = 'vless://12345678-1234-1234-1234-123456789abc@8.8.8.8:443';
  test('a mirror wins only after the asynchronous check passes', () async {
    final value = await CatalogDownload.firstValid(['bad', 'good'], (_) { },
      fetch: (address) async => address == 'bad' ? '<html>Access denied</html>' : profile,
      validateAsync: (text) async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await PublicCatalog.parseAsync(text);
      });
    expect(value.address, 'good');
  });
  test('two valid mirrors complete once without an error from the loser', () async {
    final value = await CatalogDownload.firstValid(['a', 'b'], (_) { },
      fetch: (address) async => profile,
      validateAsync: (text) async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      });
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(['a', 'b'], contains(value.address));
  });
  test('all mirrors failing the asynchronous check end in an error', () async {
    await expectLater(CatalogDownload.firstValid(['a', 'b'], (_) { },
      fetch: (_) async => '<html>no</html>',
      validateAsync: (text) async { await PublicCatalog.parseAsync(text); }), throwsA(isA<FormatException>()));
  });
}
