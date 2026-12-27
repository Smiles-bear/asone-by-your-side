import 'local_core/continuous_message_constants.dart';
import 'local_core/group_chat/group_context_window_planner.dart';
import 'local_core/group_chat/group_message_repository.dart';
import 'local_core/group_chat/group_models.dart';
import 'local_core/group_chat/group_round_handler.dart';
import 'local_core/group_chat/group_room_repository.dart';

import 'community_chat_context_compiler.dart';

/// 群聊的公共上下文：仅房间规则和当前群的可见基础文本。
class CommunityGroupContextBuilder {
  CommunityGroupContextBuilder({
    required CommunityChatContextCompiler chatContext,
    required GroupRoomRepository rooms,
    required GroupMessageRepository messages,
  }) : _chatContext = chatContext,
       _rooms = rooms,
       _messages = messages;

  final CommunityChatContextCompiler _chatContext;
  final GroupRoomRepository _rooms;
  final GroupMessageRepository _messages;
  final GroupContextWindowPlanner _planner = GroupContextWindowPlanner();

  Future<GroupTurnExecutionContext> build(GroupTurnRequest request) async {
    final room = await _rooms.getRoom(request.roomId);
    if (room == null || room.status != 'active') throw StateError('群聊不存在');
    if (!await _rooms.isParticipant(request.roomId, request.step.assistantId)) {
      throw StateError('助手不是当前群成员');
    }
    final conversationId = await _chatContext.primaryConversationId(
      request.step.assistantId,
    );
    final turn = await _chatContext.compileTurnContext(
      conversationId: conversationId,
      query: request.triggerMessage?.content ?? '',
      includeMemories: false,
      includeAssistantSettings: false,
    );
    final history = await _messages.listMessages(
      request.roomId,
      beforeSequence: request.message.sequence,
      limit: 120,
    );
    final groupMessages = history
        .where((message) => message.visible || message.contextVisible)
        .map((m) => _asContextMessage(m, request.triggerMessage?.messageId))
        .toList(growable: false);
    final plan = _planner.plan(
      contextWindow: turn.context['context_window'] as int,
      maxOutputTokens: turn.context['max_output_tokens'] as int,
      systemParts: [
        if (turn.context['reply_mode'] == 'continuous')
          {'kind': 'reply_mode_instruction', 'content': kContinuousPrompt},
        {
          'kind': 'group',
          'content':
              '你正在参与一个多人群聊，本次只代表当前助手发言。'
              '只基于本次群聊中的公开文本回复；不要假设拥有记忆、关系、设备、工具或隐藏资料。'
              '其他成员彼此独立，不得冒充或代答。只输出准备发送到群里的自然回复。',
        },
        {
          'kind': 'group_scene',
          'content': _sceneInstruction(room.roomInstruction),
        },
      ],
      privateMessages: const [],
      groupMessages: groupMessages,
    );
    return GroupTurnExecutionContext(
      conversationId: conversationId,
      modelSnapshot: turn.modelSnapshot,
      frozenContext: {
        'assistantId': request.step.assistantId,
        'task_type': 'group_chat',
        'max_output_tokens': plan.maxOutputTokens,
        'timestamps_enabled': turn.context['timestamps_enabled'],
        'reply_mode': turn.context['reply_mode'],
        'tools_enabled': false,
        'context_window': turn.context['context_window'],
        'retrieval_context': '{}',
        'all_system_parts': plan.systemParts,
        'all_recent_messages': plan.messages,
      },
    );
  }

  Map<String, Object?> _asContextMessage(
    GroupMessage message,
    String? triggerId,
  ) => {
    'id': message.messageId,
    if (message.speakerType == 'user' && message.attachments.isNotEmpty) ...{
      'link_context': message.attachments
          .where((a) => a.isLink && a.isAvailable)
          .map((a) => a.sourceUrl)
          .join('\n'),
      if (message.messageId == triggerId)
        'attachment_refs': [
          for (final a in message.attachments)
            if (!a.isLink &&
                a.isAvailable &&
                !(a.mimeType?.startsWith('audio/') ?? false))
              {
                'attachment_id': a.id,
                'name': a.name,
                'mime_type': a.mimeType,
                'byte_size': a.byteSize,
              },
        ],
    },
    'message_id': message.messageId,
    'turn_id': message.rootTriggerMessageId ?? message.messageId,
    'role': message.speakerType == 'user' ? 'user' : 'assistant',
    'content': message.content,
    'answer_status': message.answerStatus,
    'created_at': message.createdAt.toUtc().toIso8601String(),
  };

  String _sceneInstruction(String roomInstruction) {
    final rule = roomInstruction.trim().isEmpty
        ? '未设置额外群聊规则。'
        : roomInstruction.trim();
    return '【当前场景：多人群聊】\n'
        '成员：用户、群成员\n\n'
        '【群聊规则】\n$rule\n\n'
        '以下是群聊公开消息记录。';
  }
}
