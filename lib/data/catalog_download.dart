import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Race only publisher-listed mirrors; an HTTP 200 is not enough to win.
class CatalogDownload {
  static List<String> addresses(String original) {
    const prefix='https://raw.githubusercontent.com/igareck/vpn-configs-for-russia/main/';
    final uri=Uri.tryParse(original);
    if (!original.startsWith(prefix) || uri == null || uri.hasQuery || uri.hasFragment) return [original];
    final candidates=[original.replaceFirst('raw.githubusercontent.com','raw.githack.com'),original];
    if (original == '${prefix}Vless-Reality-White-Lists-Rus-Mobile.txt') {
      // Exact public file and publisher-documented mirror only. Never forward
      // imported subscription URLs, private tokens, or arbitrary destinations.
      candidates.add(Uri.https('translate.yandex.ru','/translate',{
        'url':'https://bitbucket.org/igareck/vpn-configs-for-russia/raw/main/Vless-Reality-White-Lists-Rus-Mobile.txt',
        'lang':'de-de',
      }).toString());
    }
    return candidates;
  }

  /// A raw GitHub URL can be mirrored through the GitHub API, which is a
  /// different hostname/path from raw.githubusercontent.com's CDN. This is
  /// used only after every publisher/raw mirror fails.
  static String? githubApiMirror(String original) {
    final uri = Uri.tryParse(original);
    if (uri == null || uri.host != 'raw.githubusercontent.com' ||
        uri.scheme != 'https' || uri.hasQuery || uri.hasFragment) {
      return null;
    }
    final parts = uri.pathSegments;
    if (parts.length < 4) return null;
    final owner = parts[0], repository = parts[1];
    late final String branch;
    late final List<String> file;
    if (parts.length >= 6 && parts[2] == 'refs' &&
        (parts[3] == 'heads' || parts[3] == 'tags')) {
      branch = parts[4];
      file = parts.sublist(5);
    } else {
      branch = parts[2];
      file = parts.sublist(3);
    }
    if (owner.isEmpty || repository.isEmpty || branch.isEmpty || file.isEmpty) return null;
    return Uri.https('api.github.com',
      '/repos/$owner/$repository/contents/${file.join('/')}',
      {'ref': branch}).toString();
  }

  /// Decode the JSON object returned by GitHub's Contents API.
  /// Files over GitHub's 1 MiB API-content threshold may omit content; those
  /// sources continue to use their raw URL and validated local cache.
  static String decodeGithubContentsResponse(String body) {
    final value = jsonDecode(body);
    if (value is! Map || value['encoding'] != 'base64' || value['content'] is! String) {
      throw const FormatException('GitHub API did not return base64 file content');
    }
    final encoded = (value['content'] as String).replaceAll(RegExp(r'\\s'), '');
    return utf8.decode(base64.decode(base64.normalize(encoded)));
  }

  static Future<String> _fetchGithubApiMirror(String address, int maxBytes) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final request = await client.getUrl(Uri.parse(address));
      request.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
      request.headers.set(HttpHeaders.userAgentHeader, 'QuietVPN-Catalog/1.1');
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('GitHub API HTTP ${response.statusCode}', uri: Uri.parse(address));
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 12))) {
        if (bytes.length + chunk.length > maxBytes * 2) {
          throw const FormatException('GitHub API catalog response too large');
        }
        bytes.addAll(chunk);
      }
      final text = decodeGithubContentsResponse(utf8.decode(bytes));
      if (utf8.encode(text).length > maxBytes) {
        throw const FormatException('Каталог слишком большой');
      }
      return text;
    } finally {
      client.close(force: true);
    }
  }

  /// [validateAsync] is an optional second check that may take time (for example
  /// parsing off the UI isolate). A mirror only wins after both checks pass.
  static Future<({String text, String address})> firstValid(List<String> addresses,
      void Function(String) validate, {required Future<String> Function(String) fetch,
      Future<void> Function(String)? validateAsync}) {
    final result = Completer<({String text, String address})>();
    var pending = addresses.length;
    if (pending == 0) return Future.error(const HttpException('Нет адресов источника'));
    for (final address in addresses) {
      () async {
        try {
          final text = await fetch(address);
          if (result.isCompleted) return;
          validate(text);
          if (validateAsync != null) {
            await validateAsync(text);
            if (result.isCompleted) return;
          }
          result.complete((text: text, address: address));
        } catch (error, stack) {
          if (--pending == 0 && !result.isCompleted) result.completeError(error, stack);
        }
      }();
    }
    return result.future;
  }

  static Future<({String text, String address})> load(String original,
      void Function(String) validate, {required int maxBytes,
      Future<void> Function(String)? validateAsync}) async {
    final clients = <HttpClient>[];
    try {
      try {
        return await firstValid(addresses(original), validate, validateAsync: validateAsync, fetch: (address) async {
          final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
          clients.add(client);
          try {
            return await (() async {
              final request = await client.getUrl(Uri.parse(address));
              request.followRedirects = false;
              final response = await request.close();
              if (response.statusCode != 200) throw HttpException('HTTP ${response.statusCode}');
              final bytes = <int>[];
              await for (final chunk in response) {
                if (bytes.length + chunk.length > maxBytes) throw const FormatException('Каталог слишком большой');
                bytes.addAll(chunk);
              }
              return utf8.decode(bytes);
            })().timeout(const Duration(seconds: 12));
          } finally { client.close(force: true); }
        });
      } catch (originalError, originalStack) {
        final mirror = githubApiMirror(original);
        if (mirror == null) Error.throwWithStackTrace(originalError, originalStack);
        try {
          final text = await _fetchGithubApiMirror(mirror, maxBytes);
          validate(text);
          await validateAsync?.call(text);
          return (text: text, address: mirror);
        } catch (_) {
          Error.throwWithStackTrace(originalError, originalStack);
        }
      }
    } finally {
      // Close the loser too: no hidden download after a valid mirror has won.
      for (final client in clients) { client.close(force: true); }
    }
  }
}
