import 'dart:convert';
import 'dart:typed_data';

import '../import_models.dart';
import '../import_source_error.dart';
import 'parser_models.dart';
import 'record_parser.dart';

/// Reads the declared index and chat files; account data remains inert.
class DeepSeekHistoryReader {
  ParsedImport? parseIfRecognized({
    required Map<String, Uint8List> entries,
    required String sourceName,
    required ImportParserLimits limits,
    Set<String> damaged = const {},
    void Function()? checkCancelled,
  }) {
    final manifest = _manifest(entries['manifest.json']);
    final declared =
        manifest is Map && manifest.containsKey('export_format_version');
    final hasIndex =
        entries.containsKey('chat_session_index.json') ||
        damaged.contains('chat_session_index.json');
    if (!declared && !hasIndex) return null;
    try {
      checkCancelled?.call();
      if (manifest is! Map ||
          manifest['export_format_version'] != 3 ||
          damaged.contains('manifest.json') ||
          damaged.contains('chat_session_index.json')) {
        throw const FormatException('deepseek_export_manifest');
      }
      final index = _json(entries['chat_session_index.json'], limits);
      if (index is! List || index.length > limits.maxArchiveFiles) {
        throw const FormatException('deepseek_export_index');
      }
      final conversations = <SourceConversation>[];
      final ids = <String>{};
      for (final row in index) {
        checkCancelled?.call();
        conversations.add(
          _session(
            row,
            entries,
            ids,
            damaged,
            limits,
            sourceName,
            checkCancelled,
          ),
        );
      }
      final sessionPaths = {...entries.keys, ...damaged}
          .where(
            (path) => RegExp(r'^chat_sessions/[^/]+\.json$').hasMatch(path),
          )
          .toSet();
      if (sessionPaths.length != ids.length ||
          ids.any((id) => !sessionPaths.contains('chat_sessions/$id.json'))) {
        throw const FormatException('deepseek_export_index_coverage');
      }
      final hasText = conversations.any((c) => c.messages.isNotEmpty);
      return _result(
        sourceName,
        conversations,
        error: hasText ? null : emptyDeepSeekHistoryExport,
      );
    } on FormatException {
      return _result(
        sourceName,
        const [],
        error: incompleteDeepSeekHistoryExport,
      );
    }
  }

  Object? _manifest(Uint8List? bytes) {
    if (bytes == null || bytes.length > 1024 * 1024) return null;
    try {
      return jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return null;
    }
  }

  SourceConversation _session(
    Object? row,
    Map<String, Uint8List> entries,
    Set<String> ids,
    Set<String> damaged,
    ImportParserLimits limits,
    String sourceName,
    void Function()? checkCancelled,
  ) {
    if (row is! Map || row['id'] is! String) {
      throw const FormatException('deepseek_export_session');
    }
    final id = row['id'] as String;
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id) || !ids.add(id)) {
      throw const FormatException('deepseek_export_session_id');
    }
    final path = 'chat_sessions/$id.json';
    if (damaged.contains(path)) {
      throw const FormatException('deepseek_export_crc');
    }
    final session = _json(entries[path], limits);
    if (session is! Map ||
        session['id'] != id ||
        session['messages'] is! List) {
      throw const FormatException('deepseek_export_session');
    }
    if (row['message_count'] != (session['messages'] as List).length) {
      throw const FormatException('deepseek_export_message_count');
    }
    final title = session['title'] is String
        ? session['title'] as String
        : row['title'] is String
        ? row['title'] as String
        : sourceName;
    return SourceConversation(
      id: 'deepseek-export:$id',
      title: title,
      messages: _currentMessages(session, checkCancelled),
    );
  }

  Object? _json(Uint8List? bytes, ImportParserLimits limits) {
    if (bytes == null || bytes.length > limits.maxInputBytes) {
      throw const FormatException('deepseek_export_entry');
    }
    return jsonDecode(utf8.decode(bytes));
  }

  List<SourceMessage> _currentMessages(
    Map session,
    void Function()? checkCancelled,
  ) {
    final nodes = <String, Map>{};
    for (final message in session['messages'] as List) {
      checkCancelled?.call();
      if (message is! Map) {
        throw const FormatException('deepseek_export_message');
      }
      final id = _nodeId(message['id']);
      if (nodes.containsKey(id)) {
        throw const FormatException('deepseek_export_duplicate');
      }
      nodes[id] = message;
    }
    if (nodes.isEmpty && session['current_message_id'] == null) return const [];
    var cursor = _nodeId(session['current_message_id']);
    final selected = <Map>[];
    final visited = <String>{};
    while (true) {
      checkCancelled?.call();
      final node = nodes[cursor];
      if (node == null || !visited.add(cursor)) {
        throw const FormatException('deepseek_export_parent_chain');
      }
      selected.add(node);
      if (node['parent_id'] == null) break;
      cursor = _nodeId(node['parent_id']);
    }
    final result = <SourceMessage>[];
    for (final node in selected.reversed) {
      checkCancelled?.call();
      final role = node['role'];
      if (role != 'USER' && role != 'ASSISTANT') {
        throw const FormatException('deepseek_export_role');
      }
      final content = _body(node, role == 'USER');
      if (content.trim().isEmpty) continue;
      final timestamp = parseTimestamp(node['inserted_at']);
      result.add(
        SourceMessage(
          id: _nodeId(node['id']),
          sequence: result.length,
          role: role == 'USER' ? 'user' : 'assistant',
          sourceRole: role as String,
          content: content,
          createdAt: timestamp.value,
          timestampStatus: timestamp.status,
        ),
      );
    }
    return result;
  }

  String _nodeId(Object? value) {
    if (value is! int && value is! String || value.toString().isEmpty) {
      throw const FormatException('deepseek_export_message_id');
    }
    return value.toString();
  }

  String _body(Map node, bool user) {
    final fragments = node['fragments'];
    if (fragments is! List) {
      throw const FormatException('deepseek_export_fragments');
    }
    final text = <String>[];
    for (final fragment in fragments) {
      if (fragment is! Map) {
        throw const FormatException('deepseek_export_fragment');
      }
      final visible = user
          ? fragment['type'] == 'REQUEST'
          : const {'RESPONSE', 'TEMPLATE_RESPONSE'}.contains(fragment['type']);
      if (!visible) continue;
      final body = fragment['content'];
      if (body is! String) throw const FormatException('deepseek_export_body');
      if (body.isNotEmpty) text.add(body);
    }
    return text.join('\n');
  }

  ParsedImport _result(
    String sourceName,
    List<SourceConversation> conversations, {
    String? error,
  }) => ParsedImport(
    bundle: ImportBundle(
      schemaVersion: importSchemaVersion,
      conversations: conversations,
    ),
    parserId: 'zip-safe-container',
    parserVersion: '2.1.0',
    containerFormat: 'deepseek_export',
    confidence: 1,
    capabilities: const {
      'roles',
      'timestamps',
      'multiple_conversations',
      'ordered_messages',
    },
    sourceName: sourceName,
    boundariesSafe: error == null,
    errors: error == null ? const [] : [error],
    warnings: error == null ? const [deepSeekHistoryScopeNotice] : const [],
  );
}
