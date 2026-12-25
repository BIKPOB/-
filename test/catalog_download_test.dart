import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/data/catalog_download.dart';
import 'package:quiet_vpn/data/public_catalog.dart';
void main() {
  test('recovery mirror is constrained to the exact public publisher file', () {
    const url='https://raw.githubusercontent.com/igareck/vpn-configs-for-russia/main/Vless-Reality-White-Lists-Rus-Mobile.txt';
    final addresses=CatalogDownload.addresses(url);
    expect(addresses.length,3);
    final mirror=Uri.parse(addresses.last);
    expect(mirror.host,'translate.yandex.ru');
    expect(mirror.queryParameters['url'],
      'https://bitbucket.org/igareck/vpn-configs-for-russia/raw/main/Vless-Reality-White-Lists-Rus-Mobile.txt');
    expect(CatalogDownload.addresses('$url?token=private'),['$url?token=private']);
    expect(CatalogDownload.addresses('https://private.example/sub?token=private').length,1);
  });
  test('raw GitHub URLs map to a safe Contents API fallback', () {
    expect(CatalogDownload.githubApiMirror(
      'https://raw.githubusercontent.com/imnocrew/vpn-configs/master/top200-ss.txt'),
      'https://api.github.com/repos/imnocrew/vpn-configs/contents/top200-ss.txt?ref=master');
    expect(CatalogDownload.githubApiMirror(
      'https://raw.githubusercontent.com/NiREvil/vless/refs/heads/main/sub/v2rayng-wg.txt'),
      'https://api.github.com/repos/NiREvil/vless/contents/sub/v2rayng-wg.txt?ref=main');
    expect(CatalogDownload.githubApiMirror(
      'https://raw.githubusercontent.com/imnocrew/vpn-configs/master/top200-ss.txt?token=private'), isNull);
    expect(CatalogDownload.githubApiMirror('https://example.com/file.txt'), isNull);
  });
  test('GitHub Contents API base64 payload decodes to the original feed', () {
    const source = 'ss://aes-256-gcm:secret@ss.example.org:443\\nvless://12345678-1234-1234-1234-123456789abc@vless.example.org:443';
    final body = jsonEncode({'encoding':'base64',
      'content':base64.encode(utf8.encode(source))});
    expect(CatalogDownload.decodeGithubContentsResponse(body), source);
    expect(() => CatalogDownload.decodeGithubContentsResponse(
      jsonEncode({'encoding':'none','content':''})), throwsFormatException);
  });
  const profile = 'vless://12345678-1234-1234-1234-123456789abc@8.8.8.8:443';
  void validate(String text) { PublicCatalog.parse(text); }
  test('blocked GitHub does not prevent publisher mirror from loading', () async {
    final value = await CatalogDownload.firstValid(['github', 'mirror'], validate,
      fetch: (address) async { if (address == 'github') throw const SocketException('blocked'); return profile; });
    expect(value.address, 'mirror');
    expect(value.text, profile);
  });
  test('fast HTML response cannot beat a valid slower catalog', () async {
    final valid = Completer<String>();
    final result = CatalogDownload.firstValid(['bad', 'good'], validate,
      fetch: (address) async => address == 'bad' ? '<html>Access denied</html>' : await valid.future);
    valid.complete(profile);
    expect((await result).address, 'good');
  });
  test('all failures resolve as an error for cache fallback', () async {
    await expectLater(CatalogDownload.firstValid(['a', 'b'], validate,
      fetch: (_) async => throw const SocketException('unavailable')), throwsA(isA<SocketException>()));
  });
  test('mirrors apply only to exact igareck repository', () {
    const original = 'https://raw.githubusercontent.com/igareck/vpn-configs-for-russia/main/BLACK_VLESS_RUS.txt';
    expect(CatalogDownload.addresses(original), [original.replaceFirst('raw.githubusercontent.com', 'raw.githack.com'), original]);
    const mobile = 'https://raw.githubusercontent.com/igareck/vpn-configs-for-russia/main/BLACK_VLESS_RUS_mobile.txt';
    expect(CatalogDownload.addresses(mobile), [mobile.replaceFirst('raw.githubusercontent.com', 'raw.githack.com'), mobile]);
    expect(CatalogDownload.addresses('https://example.com/file.txt'), ['https://example.com/file.txt']);
  });
}
