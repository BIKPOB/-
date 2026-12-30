/// Fixed phrases only: never exports remote addresses, credentials or raw logs.
class XrayFailure {
  /// True when the failure belongs to the local Windows/Xray tunnel runtime,
  /// not to the remote VPN profile. Such events must never train a server as bad.
  static bool isLocalRuntimeFailure(String? text) {
    if (text == null || text.isEmpty) return false;
    final lower = text.toLowerCase();
    const markers = [
      'vpn-адаптер или ресурс уже существует',
      'vpn-адаптер ещё не готов',
      'не удалось запустить tun-интерфейс',
      'не удалось настроить маршруты tun',
      'не удалось назначить адреса tun',
      'не удалось настроить метрику или mtu tun',
      'не удалось назначить dns tun',
      'windows filtering platform:',
      'windows отказала в доступе',
      'служба фильтрации windows недоступна',
      'ошибка устройства vpn',
      'не удалось создать vpn-адаптер',
      'локальный порт уже занят',
    ];
    return markers.any(lower.contains);
  }

  static String? explain(String text) {
    final lower = text.toLowerCase();
    const reasons = {
      'vless without tls': 'VLESS без TLS/REALITY отклонён движком',
      'unknown "fingerprint"': 'Движок не поддерживает TLS fingerprint профиля',
      'invalid "fingerprint"': 'Некорректный TLS fingerprint профиля',
      'invalid "password"': 'Некорректный ключ REALITY',
      'empty "password"': 'Отсутствует ключ REALITY',
      'invalid "shortid"': 'Некорректный short ID REALITY',
      'invalid "spiderx"': 'Некорректный путь REALITY',
      'address already in use': 'Локальный порт уже занят',
      'access is denied': 'Windows отказала в доступе',
      'unable to set routes': 'Не удалось настроить маршруты TUN',
      'unable to set ips': 'Не удалось назначить адреса TUN',
      'unable to set metric and mtu': 'Не удалось настроить метрику или MTU TUN',
      'unable to set dns': 'Не удалось назначить DNS TUN',
      'fwpmengineopen0 failed': 'Windows Filtering Platform: не удалось открыть сессию фильтрации',
      'fwpmfilteradd0 failed': 'Windows Filtering Platform: не удалось добавить защитный фильтр',
      'unable to block': 'Не удалось включить защиту от утечек вне TUN',
      'failed to start tun': 'Не удалось запустить TUN-интерфейс',
      'cannot create a file when that file already exists': 'VPN-адаптер или ресурс уже существует',
      'the device is not ready': 'VPN-адаптер ещё не готов',
      'forwarding is on': 'Пересылка пакетов или мобильная точка доступа создаёт петлю маршрутизации',
      'the system cannot find the file specified': 'Не найден файл или компонент Windows',
      'the system cannot find the path specified': 'Не найден путь к компоненту Windows',
      'element not found': 'Сетевой интерфейс или его компонент не найден',
      'the parameter is incorrect': 'Windows отклонила параметры сетевого интерфейса',
      'the object already exists': 'Сетевой объект уже существует',
      'a device attached to the system is not functioning': 'Ошибка устройства VPN',
      'there are no more endpoints available': 'Служба фильтрации Windows недоступна',
      'failed to create adapter': 'Не удалось создать VPN-адаптер',
      'failed to build': 'Конфигурация не принята движком',
      'failed to load': 'Конфигурация не загружена',
    };
    for (final entry in reasons.entries) {
      if (lower.contains(entry.key)) return entry.value;
    }
    return null;
  }
}

/// Per-process log state. Only allowlisted reasons leave the process boundary.
/// Read both streams to completion before reporting an exit.
class XraySessionLog {
  int bytes = 0;
  bool started = false;
  final reasons = <String>{};
  String _tail = '';
  void add(String text) {
    final combined = _tail + text;
    if (RegExp(r'Xray [^\r\n]* started').hasMatch(combined)) started = true;
    final reason = XrayFailure.explain(combined);
    if (reason != null) reasons.add(reason);
    if (combined.contains('Failed to start:')) reasons.add('Ошибка запуска Xray');
    _tail = combined.length > 4096 ? combined.substring(combined.length - 4096) : combined;
  }
  /// True only for the Wintun adapter collision, not every generic
  /// ERROR_ALREADY_EXISTS from an unrelated Windows subsystem.
  bool get hasWintunAdapterCollision {
    final lower = _tail.toLowerCase();
    return lower.contains('wintun') &&
        (lower.contains('cannot create a file when that file already exists') ||
         lower.contains('0x000000b7'));
  }
  String get summary => reasons.isEmpty ? 'Причина не классифицирована' : reasons.join('; ');
}
