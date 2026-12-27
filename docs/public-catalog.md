# Публичный каталог 0.7.1

«Добавить сервер → Публичные серверы VLESS / Shadowsocks» загружает список без пользовательской ссылки. После выбора и сохранения сервер подключается обычной кнопкой на главном экране.

Источник: https://github.com/Au1rxx/free-vpn-subscriptions (MIT). Используется опубликованный output/v2ray-base64.txt. Резервный снимок от 2026-10-10 включён в APK; его дата явно показывается при недоступности источника. Заявленные авторами проверки не считаются подтверждением доступности в сети пользователя. Профили сторонних владельцев могут перестать работать; гарантии скорости или доверия к оператору отсутствуют.

Загружаются только конфигурационные ссылки, не исполняемые компоненты. При загрузке: HTTPS, тайм-аут 12 секунд, лимит 2 МиБ, строгий существующий парсер, отбрасывание неизвестных протоколов/параметров и локальных литеральных IP, дедупликация, максимум 100 совместимых профилей на протокол. DNS-имена могут менять адреса; это не полноценная защита от DNS rebinding. Неизвестные названия из подписки не показываются, используется адрес узла. Список обновляется при открытии и вручную. Уже импортированные профили автоматически не заменяются.

Пинг всех элементов запускается по кнопке. Это ICMP/TCP-доступность, не тест туннеля. Подтверждение подключения VLESS/SS остаётся HTTPS-запросом через активный SOCKS. Испытание на телефоне Samsung SM-A256E не проводилось.

Исправлена диагностика: вместо зафиксированной строки 0.6.0 выводится версия установленного пакета.

## 0.7.4: WireGuard без браузера

Добавлен независимый источник https://github.com/NiREvil/vless/blob/main/sub/v2rayng-wg.txt и резервный снимок 2026-10-11. Лицензия источника включена в assets/WIREGUARD_SOURCE_LICENSE.txt. Список загружается параллельно с VLESS/Shadowsocks, неудача одного источника не удаляет другой. Сервер сохраняется по кнопке «Добавить» с названием своего источника.

Поддерживаются ссылки wireguard:// с private key, publickey, address, optional presharedkey, mtu, keepalive, dns. reserved разрешён только 0,0,0: профили, требующие нестандартных ненулевых байтов, не преобразуются с потерей параметров. Ключи/CIDR/Endpoint дополнительно проверяет существующий строгий парсер .conf. Ссылки с маркировкой Proton исключаются. Это сторонние публичные конфигурации с непроверенным сроком действия и доступностью, не автоматически выданные каждому пользователю ключи VPNBook. Общие ключи могут мешать одновременным подключениям.

Профили VPNBook индивидуальны и ограничены по сроку; в эту базу они не копируются. Браузер для загрузки каталога не используется. Смена способа импорта сама по себе не исправляет сетевые тайм-ауты.


## 0.7.5: Xray connection diagnostics

The SOCKS success reply is local acceptance, not confirmation that an outbound
VLESS/Shadowsocks connection completed. Stage text now says this explicitly.
Each verified HTTPS probe has a 20-second wall deadline (18-second read timeout),
with two endpoints and a 45-second channel deadline. The proxy startup watchdog
is 75 seconds, avoiding cancellation before both probes finish. TLS certificate
verification remains enabled. A failed pair still disconnects; unverified tunnels
are not advertised as working.

Xray INFO logs (outbound failures use this level) go to a private, non-backed-up per-session file; access logs
remain disabled. The file is reset for each connection and checked once per
second, truncating above 256 KiB during the session. Reports read at most the
last 64 KiB and export only fixed error categories, never raw log text, addresses,
keys, UUIDs, passwords, or request paths. Unknown errors are explicitly marked
as unclassified. Native tests cover nested transport errors and secret exclusion.

This corrects the premature health-check deadline and the diagnostic blind spot.
It does not prove a public server works in the user's network or establish that
a timeout was caused by filtering, stale credentials, or a specific transport.


## Local adaptive selection and background subscriptions

Android JobScheduler refreshes the configured HTTPS source groups approximately
every six hours with a network constraint and persistence across reboot. Android
may defer jobs. Downloads have byte/time limits and do not follow redirects.
Candidate downloads cannot overwrite the last foreground-validated snapshot;
Dart validates any candidate before use and falls back to the validated snapshot
and then packaged assets. Background jobs never change a running VPN.

The optional on-device selector uses a compact neural network with a
hashed sparse input, an 8-unit tanh hidden layer, and a sigmoid quality output.
Features include server properties (SNI, security, port, subnet, source,
country), crossed with network class, plus latency, exact-profile history and
radio context. It learns online with back-propagation and AdaGrad only from
confirmed connection outcomes with a measured-quality reward; TCP reachability
alone is not a positive VPN sample. The model is local, initially untrained,
and is not an LLM or a generative AI service. Its weights contain hashed
feature indices rather than profile text; no model API or profile credentials
are sent to AI providers. Version-2 and version-3 learning data remain readable;
legacy weights from incompatible models are reset when upgrading. See
docs/learning-model.md.

The user starts selection explicitly. The quick mode ranks up to 24 candidates,
screens 12 in parallel on metered networks or 24 on unmetered networks, and keeps
up to 12 full-tunnel fallbacks. Deep mode can screen 48 proxy profiles and retain
up to 24 tunnel candidates, including WireGuard. Per-candidate DNS/HTTPS and
engine timeouts remain unchanged; quick selection remains bounded to 15 seconds
and deep selection to 12 minutes.
It stops on verified HTTPS success; successful selection is not a speed benchmark
or proof of a globally best server. Cancelling or leaving the foreground stops
selection. A network-type change stops the run without training on that result.
WireGuard with a handshake but failed HTTPS is not a positive training sample.

Refreshing public lists does not extend expiring provider credentials. There is
no automatic renewal API, CAPTCHA bypass, background tunnel switching, or
guaranteed uninterrupted reconnection in this build.


## 0.7.9: selection coverage and explicit unverified manual tunnels

Six attempts now use ranked round-robin protocol groups (two of each when all
three have at least two candidates). The planned protocols and catalog counts
are displayed/exported. Automatic imports do not force a protocol-only UI filter.
Failed candidates are disconnected before comparing the underlying network again;
VPN capability metadata alone no longer aborts the remaining search.

Manual Xray sessions are retained after failed verification, matching WireGuard
behavior. The UI explicitly labels limited/unverified tunnels; automatic selection
still rejects them and disconnects before trying the next candidate. This restores
manual inspection without claiming that native startup proves Internet access.

The reported 0.7.8 Wi-Fi session has working endpoint TCP and successful protection
callbacks, but neither numeric nor domain HTTPS responses through Shadowsocks.
DNS alone cannot explain that result. These changes do not establish whether the
remaining failure is server credentials, network filtering or a core integration
defect; real-device connectivity is not claimed.

## 0.7.8: distinguish proxy transport, DNS and Android routing

The 0.7.6 protection counters were read from UI-process static fields while
the dependency runs Xray in `:RunSoLibV2RayDaemon`. Those zeros were invalid
evidence of protection failure. The daemon now writes atomic private snapshots;
the UI reports missing snapshots explicitly instead of inventing zero counts.
No credentials, destinations or socket identifiers are written to this snapshot.

Endpoint DNS and an informational TCP check bind to the active physical network
before VPN startup. The first SOCKS request now uses IPv4 ATYP with 1.1.1.1,
verified HTTPS and an expected HTTP response, eliminating target DNS from this
specific check. Domain-based alternatives remain available. Success still
requires the separate VPN-bound DNS, HTTPS and complete transfer checks.
Selection reports retain all six outcomes in memory, without profile contents.

This fixes confirmed diagnostic defects, not a proven explanation for all
reported transport timeouts. Device protection invocation and real connectivity
in the user's network require runtime verification. No success is inferred from
TCP connect alone. Network-context changes from 0.7.7 are included.

## 0.7.6: DNS routing and real Android VPN checks

Confirmed integration defect: the pinned plugin's ensureTunInbound injected
port 53/853 and resolver-IP rules targeting `direct`, but Quiet VPN had no
`direct` outbound. The checked patch removes this injection rather than adding
a DNS bypass. TUN DNS now uses the DNS outbound and HTTPS resolvers routed
through `proxy`; the DNS query inbound tag prevents routing recursion.

The app is no longer excluded from its own Xray VPN. Xray uses its registered
VpnService socket protector; counters expose success/failure. Server hostnames
are resolved before establishing the TUN, preserving SNI and transport Host,
to avoid endpoint bootstrap DNS recursion. Android and core TUN MTUs are both
1280 as a conservative packet-size setting (not proof MTU caused the failure).

SOCKS success alone no longer passes verification. Android Network.openConnection
is bound explicitly to a VPN Network for DNS/HTTPS and a 256 KiB download from
Cloudflare's speed-test endpoint. No non-VPN fallback is allowed. The small test
is not a sustained bandwidth benchmark. Downloads below 128 KiB/s remain usable
manually but are not positive AI outcomes. A six-candidate search downloads up
to 1.5 MiB of measurement payload plus protocol overhead. WireGuard selection
uses the same system check.

Diagnostics distinguish an empty Xray file from nonempty logs without recognized
errors and include per-socket protection counters. This removes two diagnostic
blind spots; it does not establish why a specific public endpoint times out in
Russia or prove its credentials are valid.


## Restored source groups and expanded search

The catalog keeps separate provenance groups for igareck RU Mobile whitelist,
RU Mobile-150, RU VLESS, RU Shadowsocks, 0xRadikal verified, Au1rxx general
subscription, NiREvil (VLESS/WireGuard as parsed), vair VLESS-alive, and
barry-far VLESS/Shadowsocks. Source families are round-robined during candidate
ordering; labels are not availability or trust claims. Android background
refresh includes each feed and preserves the original six cache indices for
installed users.

## Дополнительные источники — аудит 25 декабря 2026

В каталог добавлены четыре источника обнаружения кандидатов:

- imnocrew: отдельные base64-подписки top100 VLESS и top200 Shadowsocks;
  репозиторий указывает обновление 22.12.2026 и сортировку по скорости загрузки.
- Splate: отдельная VLESS-подписка и мобильный whitelist-пул. Автор заявляет
  обновление и региональные проверки примерно каждые три часа; это заявление
  издателя, не независимая гарантия работы из сети пользователя.

Splate whitelist содержит смешанные протоколы. Парсер Quiet VPN намеренно
сохраняет только поддерживаемые VLESS и Shadowsocks, а VMess, Trojan и
Hysteria2 не запускает и не импортирует. Все четыре потока проходят те же
ограничения HTTPS, размера, URI-парсера, проверки публичного адреса и
дедупликации, что и остальные источники. Источник мобильного whitelist
добавлен как отдельная provenance-группа, а не как подтверждение работы
на любом мобильном операторе.

Список источников расширяет пул кандидатов, но не делает их доверенными.
Статусы издателя «alive», «verified» или «быстрый» не становятся результатом
локальной проверки Quiet VPN. Перед положительным обучением требуется
успешная проверка полного VPN-туннеля; ICMP/TCP доступность сама по себе
не является доказательством работы прокси.

Проверенные ссылки:
- https://github.com/imnocrew/vpn-configs
- https://github.com/splatedk-web/vless-splate-configs-country



## Сверка текущей реализации 1.1.1 — 27 декабря 2026

Старые разделы выше описывают исторические версии каталога и прежние лимиты (в том числе максимум 100 профилей на протокол). В текущем парсере 1.1.1 такого лимита нет: каждый источник ограничен 2 МиБ, сохраняются все различные корректные профили поддерживаемых схем, а неизвестные/неподдерживаемые схемы отбрасываются. На уровне каталога поддерживаются VLESS, Shadowsocks и WireGuard; VMess, Trojan и Hysteria2 не запускаются.

Текущая конфигурация содержит 14 HTTPS feed URL:

- igareck: RU Mobile whitelist, RU Mobile-150, RU VLESS, RU Shadowsocks;
- 0xRadikal verified;
- Au1rxx general;
- NiREvil WireGuard;
- vair VLESS alive;
- barry-far VLESS и Shadowsocks;
- imnocrew VLESS top 100 и Shadowsocks top 200;
- Splate VLESS и mobile whitelist.

Android JobScheduler обновляет эти группы примерно раз в шесть часов только через unmetered-сеть (обычно Wi-Fi); полный 14-feed bulk refresh не расходует лимитный мобильный трафик. Небольшой recovery whitelist может обновляться отдельно на активной сети. Он сохраняет candidate snapshot отдельно от последнего foreground-validated snapshot. Перед использованием Dart повторно прогоняет каждый снимок через тот же строгий парсер. Windows прогревает полный каталог в фоне при запуске только если сеть не помечена как metered; быстрый поиск не ждёт сетевого обновления и использует локальные snapshots/assets.

### Внешняя доступность feed URL

Внешняя проверка 27.12.2026 получила содержимое всех 14 настроенных raw.githubusercontent.com URL. Это подтверждает доступность самих файлов из внешней точки проверки, но не доказывает, что raw GitHub доступен через конкретный российский мобильный/домашний оператор. Все эти URL используют общую инфраструктуру GitHub CDN; GitHub API fallback применяется приложением только после неудачи raw/publisher mirror и только к raw.githubusercontent.com.

Встроенные резервные снимки на момент проверки:
- public-proxies.txt: 1 038 строк — 919 VLESS и 119 Shadowsocks;
- public-wireguard.txt: 120 строк, из них 118 wireguard:// URI;
- public-recovery.txt: 83 VLESS-профиля среди 106 непустых строк; заголовок снимка датирован 14.11.2026.

Живой igareck RU Mobile whitelist при проверке имел отметку 27.12.2026 13:12 (Москва) и 10 строк конфигураций, преимущественно несколько fingerprint-вариантов на двух endpoint. Это заметно меньше встроенного снимка и подчёркивает необходимость endpoint spreading и локального теста каждого профиля; количество строк не равно количеству независимых серверов.

**Важно:** эта проверка не открывала VPN-туннели к каждому опубликованному endpoint. Feed HTTP 200, статус автора «alive/verified», DNS-ответ или TCP connect не подтверждают рабочий VPN. Доступность каждого узла нужно проверять из текущей сети пользователя отдельно: сначала протокольный handshake/HTTPS через proxy, затем полный системный туннель и HTTPS через него. Только последнее считается положительным обучающим результатом.


### Android mirror fallback update

The Android JobScheduler now uses the same fallback order as the Dart foreground loader: publisher mirror (for igareck), raw.githubusercontent.com, then GitHub Contents API. API JSON is base64-decoded and the decoded text is still revalidated by Dart before use. Each mirror request is bounded to 6-second connect/read timeouts and a 15-second total deadline so a blocked feed cannot monopolize the periodic job. A 14-feed worst case is bounded to roughly eight minutes before scheduler overhead.

GitHub Contents API may omit the inline base64 content for files larger than 1 MiB. Such a source still needs raw delivery or a publisher mirror; on failure the previous cache/bundled snapshot is retained. The API fallback is a different hostname/path, not an independent hosting provider, so it does not eliminate concentration risk in GitHub infrastructure.


### Live feed inventory, URI/endpoint-level count

The 14 live feeds were fetched and their URI lines counted (not passed through the app's Dart ProfilePolicy parser and not network-tested):

| Scheme | Raw URI lines | Unique URI strings | Distinct host:port endpoints |
|---|---:|---:|---:|
| VLESS | 7,816 | 7,679 | 3,907 |
| Shadowsocks | 3,475 | 3,475 | 1,667 |
| WireGuard | 50 | 50 | 50 |
| **Total** | **11,341** | **11,204** | **5,624** |

Four Shadowsocks lines did not yield a simple host:port under the inventory parser; the app's own profile parser remains authoritative. These counts include malformed or unsupported parameter combinations that the app may reject. They must not be presented as 11,341 usable servers. The VLESS profile-to-endpoint ratio is approximately 2:1, so the endpoint-spreading queue is important: it tests different destinations before alternate profile variants at an already-seen host:port.
