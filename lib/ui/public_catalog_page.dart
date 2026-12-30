import 'package:flutter/material.dart';
import '../core/models.dart';
import '../data/public_catalog.dart';
import '../viewmodels/vpn_view_model.dart';
import 'latency_indicator.dart';

class PublicCatalogPage extends StatefulWidget {
  const PublicCatalogPage(this.vm, {super.key});
  final VpnViewModel vm;
  @override State<PublicCatalogPage> createState() => _PublicCatalogPageState();
}
class _PublicCatalogPageState extends State<PublicCatalogPage> {
  PublicCatalogResult? result;
  String protocol = 'vless';
  String? error;
  bool loading = false, adding = false;
  List<VpnServer> _items = const [];
  @override void initState() { super.initState(); refresh(); }
  void _rebuildItems() {
    final all = result?.servers.where((s) => s.protocol == protocol) ?? const <VpnServer>[];
    _items = widget.vm.sortedServers(all);
  }
  void _toggleSort() {
    widget.vm.toggleServerSort();
    if (mounted) setState(_rebuildItems);
  }
  @override void dispose() { super.dispose(); }
  Future<void> refresh() async {
    if (loading || adding) return;
    setState(() { loading = true; error = null; });
    try {
      final loaded = await PublicCatalog.shared.load();
      widget.vm.registerHealthCatalog(loaded.servers);
      if (mounted) setState(() { result = loaded; _rebuildItems(); });
    } catch (_) {
      if (mounted) setState(() => error = 'Не удалось загрузить каталог. Попробуйте обновить позже.');
    } finally { if (mounted) setState(() => loading = false); }
  }
  Future<void> add(VpnServer server) async {
    if (adding) return;
    setState(() { adding = true; error = null; });
    try {
      await widget.vm.importProfile(server.profile, server.name, 'Публичный · ${server.source}');
      if (mounted) Navigator.popUntil(context, (route) => route.isFirst);
    } catch (_) {
      if (mounted) setState(() => error = 'Не удалось сохранить сервер');
    } finally { if (mounted) setState(() => adding = false); }
  }
  @override Widget build(BuildContext context) {
    return Scaffold(appBar: AppBar(title: const Text('Публичные серверы'), actions: [
      IconButton(onPressed: _toggleSort,
        tooltip: widget.vm.fastestFirst ? 'Быстрые сначала · изменить сортировку'
          : 'Исходный порядок · сортировать по задержке',
        icon: Icon(widget.vm.fastestFirst ? Icons.speed : Icons.sort)),
      IconButton(onPressed: loading || adding ? null : refresh, tooltip: 'Обновить базу', icon: const Icon(Icons.refresh)),
    ]), body: Column(children: [
      if (loading || adding) const LinearProgressIndicator(),
      Padding(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (error != null) Text(error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
        Row(children: [
          if (result != null) Expanded(child: Text('Серверов: ${_items.length}',
            maxLines: 1, overflow: TextOverflow.ellipsis)),
          IconButton(
            tooltip: 'Как работает проверка серверов',
            onPressed: () => showDialog<void>(context: context, builder: (context) => AlertDialog(
              title: const Text('Проверка серверов'),
              content: const Text('Цвет отражает проверенный HTTPS через прокси, а не ICMP. '
                'Полный системный VPN проверяется при подключении. Доступность общедоступных серверов '
                'может меняться. База обновляется примерно раз в 6 часов. '
                'Выберите сервер, добавьте его и подключитесь на главном экране.'),
              actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Закрыть'))],
            )),
            icon: const Icon(Icons.info_outline, size: 20),
          ),
        ]),
        Wrap(spacing: 8, children: [
          ChoiceChip(label: const Text('WireGuard'), selected: protocol == 'wireguard', onSelected: (_) => setState(() { protocol = 'wireguard'; _rebuildItems(); })),
          ChoiceChip(label: const Text('VLESS'), selected: protocol == 'vless', onSelected: (_) => setState(() { protocol = 'vless'; _rebuildItems(); })),
          ChoiceChip(label: const Text('Shadowsocks'), selected: protocol == 'shadowsocks', onSelected: (_) => setState(() { protocol = 'shadowsocks'; _rebuildItems(); })),
          TextButton(onPressed: loading || result == null ? null : widget.vm.refreshLatency, child: const Text('Проверить подключение всех')),
        ]),
      ])),
      Expanded(child: _items.isEmpty ? Center(child: Text(loading ? 'Загрузка базы…' : 'Нет совместимых серверов этого протокола')) : ListView.builder(
        itemCount: _items.length, itemBuilder: (context, index) {
          final server = _items[index];
          return ListTile(
            key: ValueKey(server.id),
            title: Text(server.name, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${PublicCatalog.sourceGroup(server)} · ${server.source}',
                maxLines: 1, overflow: TextOverflow.ellipsis),
              ListenableBuilder(
                listenable: widget.vm,
                builder: (context, _) => LatencyIndicator(widget.vm.serverHealth(server)),
              ),
            ]),
            trailing: TextButton(onPressed: adding ? null : () => add(server), child: const Text('Добавить')),
          );
        })),
    ]));
  }
}
