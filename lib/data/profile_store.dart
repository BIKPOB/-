import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../core/models.dart';
import '../core/profile_policy.dart';

class ProfileStore {
  final _storage = const FlutterSecureStorage();
  Future<String?> loadNetworkLab() => _storage.read(key: 'network.lab.v1');
  Future<void> saveNetworkLab(String value) => _storage.write(key: 'network.lab.v1', value:value);
  Future<String?> loadAttempts() => _storage.read(key: 'attempts.v1');
  Future<void> saveAttempts(String value) => _storage.write(key: 'attempts.v1', value: value);
  Future<String?> loadSelector() => _storage.read(key: 'selector.v2');
  Future<void> saveSelector(String value) => _storage.write(key: 'selector.v2', value: value);
  Future<String?> loadProtocolHealth() => _storage.read(key: 'protocol.health.v1');
  Future<void> saveProtocolHealth(String value) =>
      _storage.write(key: 'protocol.health.v1', value: value);
  /// Removes all persisted model, training, measurement and search-history data.
  /// Imported profiles and their credentials use separate keys and are preserved.
  Future<void> clearLearningData() async {
    await Future.wait([
      _storage.delete(key: 'selector.v2'),
      _storage.delete(key: 'network.lab.v1'),
      _storage.delete(key: 'attempts.v1'),
      _storage.delete(key: 'protocol.health.v1'),
    ]);
  }
  Future<List<VpnServer>> load() async {
    final raw = await _storage.read(key: 'imports.v1');
    if (raw == null) return [];
    return decodeProfiles(raw);
  }
  static List<VpnServer> decodeProfiles(String raw) {
    final result = <VpnServer>[];
    for (final entry in jsonDecode(raw) as List) {
      try {
        final json = Map<String, dynamic>.from(entry as Map);
        if (json['protocol'] == 'openvpn' || json['protocol'] == null) continue;
        final parsed = ProfilePolicy.parse(json['profile'] as String);
        json['protocol'] = parsed.protocol;
        json['profile'] = parsed.text;
        json['host'] = parsed.host; json['port'] = parsed.port;
        json['transport'] = parsed.transport;
        result.add(VpnServer.fromJson(json));
      } on FormatException { continue; }
    }
    return result;
  }
  Future<void> save(List<VpnServer> servers) => _storage.write(
    key: 'imports.v1', value: jsonEncode(servers.map((s) => s.toJson()).toList()));

  Future<Credentials?> credentials(String id) async {
    final raw = await _storage.read(key: 'auth.$id');
    if (raw == null) return null;
    final j = jsonDecode(raw) as Map<String, dynamic>;
    return Credentials(j['username'] as String, j['password'] as String);
  }
  Future<void> saveCredentials(String id, Credentials credentials) => _storage.write(
    key: 'auth.$id', value: jsonEncode({'username': credentials.username, 'password': credentials.password}));
  Future<void> removeCredentials(String id) => _storage.delete(key: 'auth.$id');
}
