import 'local_core/chat/local_chat_service.dart';
import 'local_core/core_database.dart';
import 'local_core/import/content_hash.dart';
import 'local_core/group_chat/group_branch_cascade_service.dart';
import 'local_core/group_chat/group_attachment_repository.dart';
import 'local_core/group_chat/group_conversation_service.dart';
import 'local_core/group_chat/group_generation_events.dart';
import 'local_core/group_chat/group_message_repository.dart';
import 'local_core/group_chat/group_models.dart';
import 'local_core/group_chat/group_round_handler.dart';
import 'local_core/group_chat/group_round_repository.dart';
import 'local_core/group_chat/group_room_repository.dart';
import 'local_core/local_job_registry.dart';
import 'local_core/local_job_service.dart';

import 'community_group_context_builder.dart';

/// 社区版的持久化群聊轮次执行器。
///
/// 轮次、步骤和回答版本沿用正式状态机；稳定轮次没有私有后处理钩子。
class CommunityGroupRoundEngine {
  CommunityGroupRoundEngine({
    required CoreDatabase database,
    required LocalChatService chat,
    required CommunityGroupContextBuilder contextBuilder,
    required GroupRoomRepository rooms,
    required GroupMessageRepository messages,
    GroupAssistantTurnRunner? turnRunner,
  }) : _coreDatabase = database,
       _messages = messages,
       _rounds = GroupRoundRepository(
         coreDatabase: database,
         messageRepository: messages,
       ),
       _registry = LocalJobRegistry.create(),
       _events = GroupGenerationEventBus() {
    _jobs = LocalJobService(coreDatabase: database, registry: _registry);
    _attachments = GroupAttachmentRepository(coreDatabase: database);
    _branches = GroupBranchCascadeService(
      coreDatabase: database,
      roomRepository: rooms,
      messageRepository: messages,
      roundRepository: _rounds,
      jobService: _jobs,
    );
    _conversation = GroupConversationService(
      coreDatabase: database,
      roomRepository: rooms,
      messageRepository: messages,
      roundRepository: _rounds,
      jobService: _jobs,
      branchRegenerator: (messageId) async {
        final result = await _branches.regenerateFromAssistantMessage(
          messageId,
        );
        final jobId = result.jobId;
        if (jobId == null) throw StateError('重新回答未开始，请重试');
        return GroupRoundLaunch(round: result.round, jobId: jobId);
      },
    );
    _registry.register(
      GroupRoundHandler(
        coreDatabase: database,
        roundRepository: _rounds,
        messageRepository: messages,
        turnRunner:
            turnRunner ??
            LocalChatGroupTurnRunner(
              chatService: chat,
              contextBuilder: contextBuilder.build,
            ),
        eventBus: _events,
        stableRoundHook: null,
      ),
    );
  }

  final CoreDatabase _coreDatabase;
  final GroupMessageRepository _messages;
  Future<List<GroupMessage>> mention(String roomId, String id) async {
    final launch = await _conversation.startAssistantTurn(
      roomId: roomId,
      assistantId: id,
    );
    await _jobs.runToCompletion(launch.jobId);
    return _messages.listMessages(roomId, limit: 200);
  }

  Future<void> switchVersion(String message, String version) async {
    final result = await _branches.switchAnswerVersion(
      messageId: message,
      answerVersionId: version,
    );
    final id = result.launch?.jobId;
    if (id != null) await _jobs.runToCompletion(id);
  }

  Future<void> editAssistantMessage({
    required String messageId,
    required String content,
  }) async {
    final normalized = content.trim();
    if (normalized.isEmpty) throw ArgumentError('消息内容不能为空');
    final database = await _coreDatabase.open();
    late String roomId;
    await database.transaction((txn) async {
      final rows = await txn.query(
        'group_messages',
        where:
            "message_id = ? AND speaker_type = 'assistant' AND is_deleted = 0",
        whereArgs: <Object?>[messageId],
        limit: 1,
      );
      if (rows.isEmpty) throw StateError('可编辑的群助手消息不存在');
      final row = rows.single;
      roomId = row['room_id']! as String;
      final active = await txn.rawQuery(
        '''SELECT 1 FROM group_rounds
           WHERE room_id = ?
             AND status IN ('queued', 'running', 'cancel_requested') LIMIT 1''',
        <Object?>[roomId],
      );
      if (active.isNotEmpty) throw StateError('当前群回复尚未结束');
      final now = DateTime.now().toUtc().toIso8601String();
      final hash = sha256Text(normalized);
      await txn.update(
        'group_messages',
        <String, Object?>{
          'content': normalized,
          'content_hash': hash,
          'revision': (row['revision']! as int) + 1,
          'updated_at': now,
        },
        where: 'message_id = ?',
        whereArgs: <Object?>[messageId],
      );
      final answerVersionId = row['current_answer_version_id'] as String?;
      if (answerVersionId != null) {
        await txn.update(
          'group_answer_versions',
          <String, Object?>{'content': normalized, 'completed_at': now},
          where: 'answer_version_id = ?',
          whereArgs: <Object?>[answerVersionId],
        );
      }
      await txn.delete(
        'group_message_segments',
        where: 'message_id = ?',
        whereArgs: <Object?>[messageId],
      );
      await txn.update(
        'group_message_voice_assets',
        <String, Object?>{'state': 'invalidated', 'updated_at': now},
        where: "message_id = ? AND state IN ('generating', 'ready')",
        whereArgs: <Object?>[messageId],
      );
      final rootId = row['root_trigger_message_id'] as String?;
      if (rootId != null) {
        await txn.update(
          'group_messages',
          <String, Object?>{'upstream_status': 'stale', 'updated_at': now},
          where:
              "room_id = ? AND sequence > ? AND root_trigger_message_id = ? AND speaker_type = 'assistant' AND is_deleted = 0",
          whereArgs: <Object?>[roomId, row['sequence'], rootId],
        );
      }
    });
  }

  Future<List<GroupAnswerVersion>> listAnswerVersions(String messageId) async {
    final database = await _coreDatabase.open();
    final rows = await database.query(
      'group_answer_versions',
      where: 'message_id = ?',
      whereArgs: [messageId],
      orderBy: 'version_number ASC',
    );
    return rows.map(GroupAnswerVersion.fromRow).toList(growable: false);
  }

  final GroupRoundRepository _rounds;
  final LocalJobRegistry _registry;
  final GroupGenerationEventBus _events;
  late final LocalJobService _jobs;
  late final GroupConversationService _conversation;
  late final GroupBranchCascadeService _branches;
  late final GroupAttachmentRepository _attachments;

  Future<void> stop(String roomId) => _conversation.stopRoom(roomId);

  Future<void> edit(String messageId, String text) async {
    final result = await _branches.editUserMessage(
      messageId: messageId,
      content: text,
    );
    final job = result.launch.jobId;
    if (job != null) await _jobs.runToCompletion(job);
  }

  Future<void> remove(String messageId) async {
    await _messages.softDelete(messageId);
    await _attachments.removeAllForMessage(messageId);
  }

  Future<List<GroupMessage>> sendWithFiles({
    required String roomId,
    required String content,
    String? target,
    required Future<void> Function(GroupAttachmentRepository, String) attach,
  }) async {
    final user = await _conversation.postUserMessage(
      roomId: roomId,
      content: content,
    );
    late final GroupRoundLaunch launch;
    try {
      await attach(_attachments, user.messageId);
      launch = target == null
          ? await _conversation.startSequentialRoundForUserMessage(
              roomId: roomId,
              messageId: user.messageId,
            )
          : await _conversation.startAssistantTurnForUserMessage(
              roomId: roomId,
              assistantId: target,
              messageId: user.messageId,
            );
    } catch (_) {
      await remove(user.messageId);
      rethrow;
    }
    await _jobs.runToCompletion(launch.jobId);
    return _messages.listMessages(roomId, limit: 200);
  }

  Stream<GroupGenerationEvent> get events => _events.events;

  Future<List<GroupMessage>> send({
    required String roomId,
    required String content,
  }) async {
    final launch = await _conversation.sendUserMessageAndStartSequentialRound(
      roomId: roomId,
      content: content,
    );
    await _jobs.runToCompletion(launch.jobId);
    return _messages.listMessages(roomId, limit: 200);
  }

  /// 仅点名一名已加入房间的助手发言，仍使用同一持久化轮次状态机。
  Future<List<GroupMessage>> sendToAssistant({
    required String roomId,
    required String assistantId,
    required String content,
  }) async {
    final launch = await _conversation.sendUserMessageToAssistant(
      roomId: roomId,
      assistantId: assistantId,
      content: content,
    );
    await _jobs.runToCompletion(launch.jobId);
    return _messages.listMessages(roomId, limit: 200);
  }

  /// 从指定助手回答开始重生成后续当前分支；社区版不触发派生数据副作用。
  Future<List<GroupMessage>> regenerateAssistantMessage(
    String messageId,
  ) async {
    final launch = await _conversation.regenerateFromAssistantMessage(
      messageId,
    );
    await _jobs.runToCompletion(launch.jobId);
    return _messages.listMessages(launch.round.roomId, limit: 200);
  }

  Future<void> dispose() => _events.close();
}
