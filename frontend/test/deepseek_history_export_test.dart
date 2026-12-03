import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:azruiyoi_community/public_core.dart';
import 'package:azruiyoi_community/local_core/core_database.dart';
import 'package:azruiyoi_community/local_core/import/import_plan.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:azruiyoi_community/local_core/import/import_source_error.dart';
import 'package:azruiyoi_community/local_core/import/parsers/parser_registry.dart';
import 'package:azruiyoi_community/local_core/import/parsers/parser_models.dart';

Map<String, Object?> deepSeekNativeMessage(
  int id,
  int? parent,
  String role,
  String text,
) => {
  'id': id,
  'parent_id': parent,
  'role': role,
  'status': 'FINISHED',
  'inserted_at': '2026-11-30T10:00:00.123456+08:00',
  'fragments': [
    if (role == 'ASSISTANT') {'type': 'THINK', 'content': 'hidden-thinking'},
    {'type': role == 'USER' ? 'REQUEST' : 'RESPONSE', 'content': text},
    if (role == 'ASSISTANT')
      {
        'type': 'TOOL_SEARCH',
        'queries': ['hidden-search'],
      },
  ],
};

Map<String, Object?> deepSeekExportPayload() {
  final a = <String, Object?>{
    'id': 'session-a',
    'title': '合成会话甲',
    'current_message_id': 4,
    'messages': [
      deepSeekNativeMessage(5, 3, 'ASSISTANT', 'unselected-alternative'),
      deepSeekNativeMessage(4, 3, 'ASSISTANT', '合成回答二'),
      deepSeekNativeMessage(2, 1, 'ASSISTANT', '合成回答一'),
      deepSeekNativeMessage(1, null, 'USER', '  合成问题\n第二行  '),
      deepSeekNativeMessage(3, 2, 'USER', '合成追问'),
    ],
  };
  final b = <String, Object?>{
    'id': 'session-b',
    'title': '合成会话乙',
    'current_message_id': 2,
    'messages': [
      deepSeekNativeMessage(1, null, 'USER', '合成乙问题'),
      {
        ...deepSeekNativeMessage(2, 1, 'ASSISTANT', ''),
        'status': 'CONTENT_FILTER',
        'fragments': [
          {'type': 'TEMPLATE_RESPONSE', 'content': '合成固定答复'},
        ],
      },
    ],
  };
  return {
    'manifest.json': {'export_format_version': 3},
    'user.json': {
      'mobile': {'mobile_number': 'private-profile-only'},
    },
    'chat_sessions/session-a.json': a,
    'chat_sessions/session-b.json': b,
    'chat_session_index.json': [
      {'id': 'session-b', 'title': b['title'], 'message_count': 2},
      {'id': 'session-a', 'title': a['title'], 'message_count': 5},
    ],
  };
}

Uint8List zipBytes([Map<String, Object?>? payload]) {
  final archive = Archive();
  for (final entry in (payload ?? deepSeekExportPayload()).entries) {
    final bytes = utf8.encode(jsonEncode(entry.value));
    archive.addFile(ArchiveFile(entry.key, bytes.length, bytes));
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

Future<ParsedImport> parseArchive([Map<String, Object?>? payload]) async {
  final source = ImportFileSource(
    name: 'history.zip',
    bytes: zipBytes(payload),
  );
  return ParserRegistry.defaults()
      .select(source)
      .parse(source, limits: const ImportParserLimits());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('两个会话存在相同消息编号时仍能按导入计划分别入库', () async {
    sqfliteFfiInit();
    final root = await Directory.systemTemp.createTemp('community-history-');
    final db = CoreDatabase.forTesting(
      databaseFactory: databaseFactoryFfi,
      supportDirectoryProvider: () async => root,
    );
    addTearDown(() async {
      await db.close();
      await root.delete(recursive: true);
    });
    final core = PublicCore(database: db);
    await core.open();
    final created = await core.imports.createImportFromBytes(
      'history.zip',
      zipBytes(),
    );
    expect(created.preview.messageCount, 6);
    final ids = ['deepseek-export:session-b', 'deepseek-export:session-a'];
    await core.imports.submitGroupedImportPlan(
      created.job.jobId,
      GroupedImportPlan(
        groups: [
          for (final id in ids)
            ImportPlanGroup(
              groupId: id,
              sourceConversationIds: [id],
              assistantName: id,
              conversationTitle: id,
            ),
        ],
        conversationOrder: ids,
      ),
    );
    await core.imports.startImport(created.job.jobId);
    final timer = Stopwatch()..start();
    while (true) {
      final job = (await core.imports.getImportStatus(created.job.jobId))!;
      if (job.isTerminal) {
        expect(job.status, 'completed');
        break;
      }
      if (timer.elapsed > const Duration(seconds: 10)) fail('导入超时');
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    final conversations = await core.conversations.getConversations();
    expect(conversations.map((c) => c.title), unorderedEquals(ids));
    for (final c in conversations) {
      final messages = await core.messages.getMessages(c.id);
      expect(
        messages.map((m) => m.content),
        c.title == ids.first
            ? ['合成乙问题', '合成固定答复']
            : ['  合成问题\n第二行  ', '合成回答一', '合成追问', '合成回答二'],
      );
    }
  });
  test('原生ZIP按索引和当前父链恢复正文、角色与原时区时间', () async {
    final parsed = await parseArchive();
    expect(parsed.canStart, isTrue);
    expect(parsed.containerFormat, 'deepseek_export');
    expect(parsed.warnings, [deepSeekHistoryScopeNotice]);
    final conversations = parsed.bundle.conversations;
    expect(conversations.map((c) => c.title), ['合成会话乙', '合成会话甲']);
    final a = conversations.last.messages;
    expect(a.map((m) => m.id), ['1', '2', '3', '4']);
    expect(a.map((m) => m.role), ['user', 'assistant', 'user', 'assistant']);
    expect(a.first.content, '  合成问题\n第二行  ');
    expect(a.first.createdAt, DateTime.utc(2026, 11, 30, 2, 0, 0, 123, 456));
    expect(a.first.timestampStatus, 'exact');
    expect(conversations.first.messages.last.content, '合成固定答复');
    final serialized = jsonEncode(parsed.bundle.toJson());
    for (final hidden in [
      'private-profile-only',
      'hidden-thinking',
      'hidden-search',
      'unselected-alternative',
    ]) {
      expect(serialized, isNot(contains(hidden)));
    }
  });

  final mutations = <String, void Function(Map<String, Object?>)>{
    '缺会话文件': (p) => p.remove('chat_sessions/session-a.json'),
    '索引遗漏已有会话': (p) => (p['chat_session_index.json'] as List).removeLast(),
    '未知版本': (p) => (p['manifest.json'] as Map)['export_format_version'] = 4,
    '当前ID缺失': (p) =>
        (p['chat_sessions/session-a.json'] as Map)['current_message_id'] = 999,
    '断父节点': (p) =>
        ((p['chat_sessions/session-a.json'] as Map)['messages']
                as List)[1]['parent_id'] =
            999,
    '父链循环': (p) =>
        ((p['chat_sessions/session-a.json'] as Map)['messages']
                as List)[4]['parent_id'] =
            4,
    '重复消息ID': (p) =>
        ((p['chat_sessions/session-a.json'] as Map)['messages']
                as List)[0]['id'] =
            4,
    '未知角色': (p) =>
        ((p['chat_sessions/session-a.json'] as Map)['messages']
                as List)[1]['role'] =
            'TOOL',
    '正文不是字符串': (p) =>
        (((p['chat_sessions/session-a.json'] as Map)['messages']
                as List)[1]['fragments']
            as List)[1] = {
          'type': 'RESPONSE',
          'content': {'secret': 'private-profile-only'},
        },
    '索引数量不一致': (p) =>
        (p['chat_session_index.json'] as List)[0]['message_count'] = 500,
    '重复会话ID': (p) => (p['chat_session_index.json'] as List).add(
      (p['chat_session_index.json'] as List).first,
    ),
  };
  for (final entry in mutations.entries) {
    test('${entry.key}安全拒绝且不暴露原记录', () async {
      final payload = deepSeekExportPayload();
      entry.value(payload);
      final result = await parseArchive(payload);
      expect(result.canStart, isFalse);
      expect(result.errors, [incompleteDeepSeekHistoryExport]);
      expect(result.bundle.conversations, isEmpty);
    });
  }
}
