import 'dart:async';
import 'package:flutter/material.dart';
import 'features/world/world_entries.dart';
import 'local_core/world/world_entry_store.dart';
import 'widgets/asone_app_bar.dart';

class CommunityWorldSearchPage extends StatefulWidget {
  const CommunityWorldSearchPage({
    super.key,
    required this.api,
    required this.assistantId,
    required this.onOpen,
  });
  final WorldEntryStore api;
  final String assistantId;
  final Future<void> Function(WorldEntry) onOpen;

  @override
  State<CommunityWorldSearchPage> createState() =>
      _CommunityWorldSearchPageState();
}

class _CommunityWorldSearchPageState extends State<CommunityWorldSearchPage> {
  final _text = TextEditingController();
  final _scroll = ScrollController();
  List<WorldEntry> _matches = [];
  String _query = '';
  bool _failed = false;
  int _searchRevision = 0;

  @override
  void dispose() {
    _searchRevision++;
    _text.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final revision = ++_searchRevision;
    final query = _text.text.trim();
    List<WorldEntry> matches;
    try {
      matches = await widget.api.search(widget.assistantId, query);
    } catch (_) {
      if (!mounted || revision != _searchRevision) return;
      setState(() => _failed = true);
      return;
    }
    if (!mounted || revision != _searchRevision || query != _text.text.trim()) {
      return;
    }
    setState(() {
      _failed = false;
      _query = query;
      _matches = matches;
    });
  }

  Future<void> _open(WorldEntry entry) async {
    FocusScope.of(context).unfocus();
    await widget.onOpen(entry);
    if (mounted) await _search();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: const AsOneAppBar(title: '搜索条目'),
    body: Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: TextField(
            key: const Key('world-search-field'),
            controller: _text,
            autofocus: true,
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              hintText: '搜索标题、内容或关键词',
              suffixIcon: IconButton(
                tooltip: '清除',
                icon: const Icon(Icons.clear),
                onPressed: () {
                  _text.clear();
                  unawaited(_search());
                },
              ),
            ),
            onChanged: (_) => unawaited(_search()),
          ),
        ),
        Expanded(
          child: _failed
              ? Center(
                  child: TextButton(
                    onPressed: _search,
                    child: const Text('搜索失败，重试'),
                  ),
                )
              : _query.isNotEmpty && _matches.isEmpty
              ? const Center(child: Text('没有找到相符的条目'))
              : ListView.builder(
                  key: const PageStorageKey('world-search-results'),
                  controller: _scroll,
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 32),
                  itemCount: _matches.length,
                  itemBuilder: (_, index) {
                    final entry = _matches[index];
                    return ListTile(
                      key: ValueKey('world-search-entry-${entry.id}'),
                      title: Text(entry.title),
                      subtitle: Text(entry.category),
                      onTap: () => _open(entry),
                    );
                  },
                ),
        ),
      ],
    ),
  );
}
