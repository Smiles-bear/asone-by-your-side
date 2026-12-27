import 'dart:async';
import 'package:dio/dio.dart';
import 'widgets/asone_chat_composer_parts.dart';
import 'community_attachments.dart';
import 'community_media.dart';
import 'community_services.dart';
import 'community_voice.dart';
import 'package:asone_contracts/asone_contracts.dart';
import 'local_core/group_chat/group_models.dart';
import 'pages/model_service_list_page.dart';
import 'package:flutter/material.dart';

import 'theme/asone_theme.dart';
import 'widgets/asone_app_bar.dart';
import 'widgets/asone_avatar.dart';
import 'widgets/asone_button.dart';
import 'widgets/asone_feedback.dart';
import 'widgets/asone_surface.dart';
import 'community_assistant_page.dart';
import 'public_core.dart';

class CommunityGroupPage extends StatefulWidget {
  const CommunityGroupPage({super.key, this.initialRoomId});

  final String? initialRoomId;

  @override
  State<CommunityGroupPage> createState() => _CommunityGroupPageState();
}

class _CommunityGroupPageState extends State<CommunityGroupPage> {
  List<GroupRoom> _rooms = const [];
  List<Assistant> _assistants = const [];
  GroupRoom? _room;
  List<GroupMessage> _messages = const [];
  Map<String, String> _assistantNames = const {};
  String? _targetAssistantId;
  String? _error;
  bool _loading = true;
  bool _sending = false;

  PublicCore? get _core {
    final core = OpenCoreBinding.instance;
    return core is PublicCore ? core : null;
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final core = _core;
    if (core == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '群聊需要社区版本地核心。';
        });
      }
      return;
    }
    final results = await Future.wait<Object>([
      core.groupChat.listRooms(),
      core.assistants.getAssistants(),
    ]);
    if (!mounted) return;
    setState(() {
      _rooms = results[0] as List<GroupRoom>;
      _assistants = results[1] as List<Assistant>;
      _loading = false;
    });
    final initialRoomId = widget.initialRoomId;
    if (initialRoomId != null &&
        _rooms.any((room) => room.roomId == initialRoomId)) {
      await _openRoom(
        _rooms.firstWhere((room) => room.roomId == initialRoomId),
      );
    }
  }

  Future<void> _openModelServices() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(builder: (_) => const ModelServiceListPage()),
    );
    await _load();
  }

  Future<void> _createRoom() async {
    final core = _core;
    if (core == null) return;
    final room = await Navigator.of(context).push<GroupRoom>(
      MaterialPageRoute(
        builder: (_) => _GroupCreatePage(assistants: _assistants),
      ),
    );
    if (room == null || !mounted) return;
    await _load();
    await _openRoom(room);
  }

  Future<void> _openRoom(GroupRoom room) async {
    final core = _core;
    if (core == null) return;
    setState(() {
      if (_room?.roomId != room.roomId) {
        _attachments.clear();
        _composer.clear();
        _shortcuts = false;
      }
      _room = room;
      _messages = const [];
      _assistantNames = const {};
      _targetAssistantId = null;
      _error = null;
      _loading = true;
    });
    try {
      final participants = await core.groupChat.participantsForRoom(
        room.roomId,
      );
      final names = <String, String>{};
      for (final participant in participants) {
        final assistant = await OpenCoreBinding.instance.assistants
            .getAssistant(participant.assistantId);
        names[participant.assistantId] = assistant?.name ?? '未知成员';
      }
      final messages = await core.groupChat.messagesForRoom(room.roomId);
      await _readSegments(room, messages);
      if (!mounted || _room?.roomId != room.roomId) return;
      setState(() {
        _messages = messages;
        _assistantNames = names;
        _bottom();
        if (!room.sequentialEnabled) {
          _targetAssistantId = names.keys.firstOrNull;
        }
        _loading = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '群聊记录加载失败，请稍后重试。';
        });
      }
    }
  }

  Future<void> _settings() async {
    final room = _room;
    final core = _core;
    if (_loading || _sending || room == null || core == null) return;
    final saved = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) =>
            _GroupSettings(room: room, names: _assistantNames, core: core),
      ),
    );
    if (!mounted || saved != true) return;
    final next = await core.groupRooms.getRoom(room.roomId);
    if (mounted && next != null) await _openRoom(next);
  }

  final _composer = TextEditingController();
  final _voice = CommunityVoice();
  final _add = GlobalKey();
  final _attachments = <PendingChatAttachment>[];
  bool _shortcuts = false;
  CancelToken? _transcript;
  final _scroll = ScrollController();

  @override
  void dispose() {
    _transcript?.cancel();
    unawaited(_voice.dispose());
    _composer.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _bottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> _shortcut(ChatShortcut action) async {
    setState(() => _shortcuts = false);
    if (action == ChatShortcut.settings) return _settings();
    try {
      final items = await pickChatAttachments(context, action);
      await checkPendingFiles([..._attachments, ...items]);
      if (mounted) setState(() => _attachments.addAll(items));
    } catch (e) {
      if (mounted) {
        setState(() => _error = e is FormatException ? e.message : '无法读取附件');
      }
    }
  }

  Future<bool> _startRecording() async {
    if (_sending || _room == null) return false;
    try {
      final ok = await _voice.start();
      if (ok && mounted) return true;
    } catch (_) {}
    if (mounted) setState(() => _error = '无法录音，请检查麦克风权限');
    return false;
  }

  Future<void> _finishRecording(bool send) async {
    final room = _room;
    if (room == null || _sending) return _voice.cancel();
    final token = _transcript = CancelToken();
    setState(() {
      _error = null;
      _sending = true;
    });
    try {
      final result = await _voice.finish((file) async {
        final profiles = <String, ServiceProfile>{};
        for (final id in _assistantNames.keys) {
          final p = await CommunityServices(id).recognition();
          if (p != null) profiles[id] = p;
        }
        if (profiles.isEmpty) throw const MediaFailure('请先为群内助手配置语音输入转写');
        if (!mounted || token.isCancelled) return '';
        final profile = await showModalBottomSheet<ServiceProfile>(
          context: context,
          useSafeArea: true,
          builder: (ctx) => ListView(
            shrinkWrap: true,
            children: [
              const ListTile(
                title: Text('选择语音转写服务'),
                subtitle: Text('录音只发送给所选转写服务，聊天模型收到转写文字。'),
              ),
              for (final entry in profiles.entries)
                ListTile(
                  title: Text(_assistantNames[entry.key]!),
                  subtitle: Text(
                    entry.value == ServiceProfile.local
                        ? '本地识别 · SenseVoice'
                        : '${entry.value.endpoint.host} · ${entry.value.model}',
                  ),
                  onTap: () => Navigator.pop(ctx, entry.value),
                ),
            ],
          ),
        );
        if (profile == null || !mounted || token.isCancelled) return '';
        final media = CommunityMedia();
        late final String value;
        try {
          value = await media.transcribe(profile, file, token);
        } finally {
          media.close();
        }
        if (send && mounted && !token.isCancelled && room == _room) {
          await _send(
            value,
            recording: PendingChatAttachment(
              kind: 'voice',
              path: file.path,
              name: '语音.wav',
              mimeType: 'audio/wav',
            ),
          );
        }
        return value;
      });
      if (!send &&
          result != null &&
          mounted &&
          room == _room &&
          !token.isCancelled) {
        _composer.text += result;
      }
    } catch (e) {
      if (mounted && !token.isCancelled) {
        setState(() => _error = e is MediaFailure ? e.message : '转写失败，请检查服务配置');
      }
    } finally {
      _transcript = null;
      if (mounted) setState(() => _sending = false);
    }
  }

  String _avatar(String? id) =>
      _assistants.where((a) => a.id == id).firstOrNull?.avatar ?? '';
  Map<String, List<String>> _segments = {};
  Future<void> _readSegments(
    GroupRoom room,
    List<GroupMessage> messages,
  ) async {
    final db = await _core!.database.open();
    final rows = await db.rawQuery(
      'SELECT s.message_id,s.content FROM group_message_segments s JOIN group_messages m ON m.message_id=s.message_id WHERE m.room_id=? AND m.is_deleted=0 ORDER BY s.segment_index',
      [room.roomId],
    );
    final parts = <String, List<String>>{};
    final current = {for (final m in messages) m.messageId: m.content};
    for (final row in rows) {
      final id = row['message_id'] as String;
      if (current.containsKey(id)) {
        (parts[id] ??= []).add(row['content'] as String);
      }
    }
    parts.removeWhere(
      (id, values) =>
          values.length < 2 ||
          values.join().replaceAll(RegExp(r'\s'), '') !=
              current[id]!.replaceAll(RegExp(r'\s'), ''),
    );
    if (_room == room) _segments = parts;
  }

  Future<void> _mention(String assistantId) async {
    final room = _room;
    if (room == null || _sending) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      final next = await _core!.groupRoundEngine.mention(
        room.roomId,
        assistantId,
      );
      await _readSegments(room, next);
      if (mounted && room == _room) {
        setState(() => _messages = next);
        _bottom();
      }
    } catch (_) {
      if (mounted) setState(() => _error = '点名失败，请检查模型服务');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _switchVersion(GroupMessage message) async {
    final room = _room!;
    final engine = _core!.groupRoundEngine;
    try {
      final versions = await engine.listAnswerVersions(message.messageId);
      if (!mounted || room != _room || _sending) return;
      final selected = await showModalBottomSheet<String>(
        context: context,
        useSafeArea: true,
        builder: (ctx) => ListView(
          shrinkWrap: true,
          children: [
            const ListTile(
              title: Text('切换回答版本'),
              subtitle: Text('切换后相关后续回复可能重新生成。'),
            ),
            for (final v in versions)
              ListTile(
                selected: v.answerVersionId == message.currentAnswerVersionId,
                title: Text('版本 ${v.versionNumber}'),
                subtitle: Text(
                  v.content,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
                onTap: () => Navigator.pop(ctx, v.answerVersionId),
              ),
          ],
        ),
      );
      if (!mounted ||
          selected == null ||
          room != _room ||
          _sending ||
          selected == message.currentAnswerVersionId) {
        return;
      }
      setState(() => _sending = true);
      try {
        await engine.switchVersion(message.messageId, selected);
        final next = await _core!.groupChat.messagesForRoom(room.roomId);
        await _readSegments(room, next);
        if (mounted && room == _room) setState(() => _messages = next);
      } finally {
        if (mounted) setState(() => _sending = false);
      }
    } catch (_) {
      if (mounted) setState(() => _error = '版本切换失败，请重试');
    }
  }

  Future<void> _changeMessage(GroupMessage message) async {
    if (_sending) return;
    final core = _core!;
    final room = _room!;
    final choice = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (message.speakerType == 'assistant') ...[
            ListTile(
              leading: const Icon(Icons.refresh),
              title: const Text('重新生成后续回复'),
              onTap: () => Navigator.pop(ctx, 'regen'),
            ),
            if (message.answerVersionCount > 1)
              ListTile(
                leading: const Icon(Icons.history),
                title: const Text('切换回答版本'),
                onTap: () => Navigator.pop(ctx, 'versions'),
              ),
          ],
          ListTile(
            leading: const Icon(Icons.edit_outlined),
            title: Text(message.speakerType == 'user' ? '编辑并重新发送' : '编辑消息'),
            onTap: () => Navigator.pop(ctx, 'edit'),
          ),
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: const Text('删除消息'),
            onTap: () => Navigator.pop(ctx, 'delete'),
          ),
        ],
      ),
    );
    if (choice == null || !mounted || _sending) return;
    if (choice == 'regen') return _regenerate(message);
    if (choice == 'versions') return _switchVersion(message);
    final user = message.speakerType == 'user';
    var text = message.content;
    final edit = choice == 'edit';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(edit ? '编辑消息' : '删除消息？'),
        scrollable: true,
        content: edit
            ? TextFormField(
                initialValue: text,
                onChanged: (v) => text = v.trim(),
                maxLines: 8,
                minLines: 2,
                decoration: InputDecoration(
                  helperText: user ? '相关的群成员回复将重新生成' : null,
                ),
              )
            : const Text('本条消息将从群聊中移除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(edit ? (user ? '重新发送' : '保存') : '删除'),
          ),
        ],
      ),
    );
    if (ok != true ||
        !mounted ||
        _sending ||
        room != _room ||
        edit && (text.isEmpty || text == message.content)) {
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      if (edit && !user) {
        await core.groupRoundEngine.editAssistantMessage(
          messageId: message.messageId,
          content: text,
        );
      } else if (edit) {
        await core.groupRoundEngine.edit(message.messageId, text);
      } else {
        await core.groupRoundEngine.remove(message.messageId);
      }
      final next = await core.groupChat.messagesForRoom(room.roomId);
      await _readSegments(room, next);
      if (mounted && room == _room) setState(() => _messages = next);
    } catch (_) {
      if (mounted) setState(() => _error = '操作未完成，请刷新群聊后重试');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _send(String value, {PendingChatAttachment? recording}) async {
    final room = _room;
    final core = _core;
    final items = recording == null ? List.of(_attachments) : [recording];
    final text = value.trim().isEmpty && items.isNotEmpty
        ? '请查看附件。'
        : value.trim();
    if (room == null ||
        core == null ||
        text.isEmpty ||
        (_sending && recording == null)) {
      return;
    }
    _shortcuts = false;
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      final target = _targetAssistantId;
      final messages = items.isNotEmpty
          ? await core.groupRoundEngine.sendWithFiles(
              roomId: room.roomId,
              content: text,
              target: target,
              attach: (repo, id) async {
                for (final item in items) {
                  if (item.url != null) {
                    await repo.attachLink(messageId: id, url: item.url!);
                  } else {
                    await repo.attachLocalFile(
                      messageId: id,
                      sourcePath: item.path!,
                      originalName: item.name,
                      mimeType: item.mimeType,
                    );
                  }
                }
              },
            )
          : target == null
          ? await core.groupChat.sendUserMessage(
              roomId: room.roomId,
              content: text,
            )
          : await core.groupChat.sendUserMessageToAssistant(
              roomId: room.roomId,
              assistantId: target,
              content: text,
            );
      await _readSegments(room, messages);
      if (mounted && _room?.roomId == room.roomId) {
        if (recording == null) {
          if (_composer.text == value) _composer.clear();
          _attachments.clear();
        }
        setState(() => _messages = messages);
        _bottom();
      }
    } catch (_) {
      if (mounted) setState(() => _error = '发送失败，请检查模型服务配置后重试。');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _regenerate(GroupMessage message) async {
    final core = _core;
    if (core == null || _sending || message.speakerType != 'assistant') return;
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      final messages = await core.groupChat.regenerateAssistantMessage(
        message.messageId,
      );
      final room = _room;
      if (room == null || room.roomId != message.roomId) return;
      await _readSegments(room, messages);
      if (mounted && room == _room) setState(() => _messages = messages);
    } catch (_) {
      if (mounted) setState(() => _error = '重新生成失败，请稍后再试。');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_room == null) return _buildRoomList(context);
    return _buildRoomDetail(context);
  }

  Widget _buildRoomList(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('群聊'),
      actions: [
        IconButton(
          key: const Key('community-group-model-services'),
          tooltip: '模型服务',
          onPressed: () async {
            await Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => const CommunityAssistantListPage(),
              ),
            );
            if (mounted) await _load();
          },
          icon: const Icon(Icons.tune_outlined),
        ),
        IconButton(
          key: const Key('community-group-create'),
          tooltip: '新建群聊',
          onPressed: _assistants.length >= 2 ? _createRoom : null,
          icon: const Icon(Icons.group_add_outlined),
        ),
      ],
    ),
    body: _loading
        ? const Center(child: CircularProgressIndicator())
        : _error != null
        ? Center(child: Text(_error!))
        : _rooms.isEmpty
        ? Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('选择至少两名助手，创建一个群聊。'),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    key: const Key('community-group-empty-action'),
                    onPressed: _assistants.length >= 2
                        ? _createRoom
                        : _openModelServices,
                    icon: Icon(
                      _assistants.length >= 2 ? Icons.group_add : Icons.tune,
                    ),
                    label: Text(_assistants.length >= 2 ? '新建群聊' : '先创建两名助手'),
                  ),
                ],
              ),
            ),
          )
        : RefreshIndicator(
            onRefresh: _load,
            child: ListView.separated(
              itemCount: _rooms.length,
              separatorBuilder: (_, _) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final room = _rooms[index];
                return ListTile(
                  key: ValueKey('community-group-room-${room.roomId}'),
                  leading: const CircleAvatar(child: Icon(Icons.groups)),
                  title: Text(room.title),
                  subtitle: Text(room.sequentialEnabled ? '顺序发言' : '点名发言'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _openRoom(room),
                );
              },
            ),
          ),
  );

  Widget _buildRoomDetail(BuildContext context) {
    final room = _room!;
    return Scaffold(
      appBar: AppBar(
        leading: BackButton(
          onPressed: () {
            _transcript?.cancel();
            unawaited(_voice.cancel());
            setState(() {
              _room = null;
              _messages = const [];
            });
            _load();
          },
        ),
        title: Text(room.title),
        actions: [
          IconButton(
            tooltip: '群聊设置',
            onPressed: _sending ? null : _settings,
            icon: const Icon(Icons.tune),
          ),
          PopupMenuButton<String?>(
            key: const Key('community-group-target-selector'),
            tooltip: '选择发言成员',
            initialValue: _targetAssistantId,
            onSelected: (assistantId) => setState(
              () => _targetAssistantId = assistantId == '' ? null : assistantId,
            ),
            itemBuilder: (context) => [
              if (room.sequentialEnabled)
                const PopupMenuItem<String?>(
                  value: '',
                  child: Text('所有成员依次回复'),
                ),
              for (final entry in _assistantNames.entries)
                PopupMenuItem<String?>(
                  value: entry.key,
                  child: Text('点名：${entry.value}'),
                ),
            ],
            icon: const Icon(Icons.alternate_email_outlined),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
            child: Text(
              _targetAssistantId == null
                  ? '所有成员依次回复'
                  : '本条仅点名 ${_assistantNames[_targetAssistantId] ?? '成员'} 回复',
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(_error!, style: const TextStyle(color: Colors.red)),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _messages.isEmpty
                ? const Center(child: Text('向群聊发送第一条消息吧'))
                : ListView.builder(
                    key: const Key('community-group-messages'),
                    controller: _scroll,
                    padding: const EdgeInsets.all(12),
                    itemCount: _messages.length,
                    itemBuilder: (context, index) {
                      final message = _messages[index];
                      final isUser = message.speakerType == 'user';
                      final name = isUser
                          ? '你'
                          : _assistantNames[message.speakerAssistantId] ?? '成员';
                      final text =
                          message.content.isEmpty &&
                              message.answerStatus == 'failed'
                          ? message.failureHint ?? '回复失败'
                          : message.content;
                      final avatar = _avatar(message.speakerAssistantId);
                      final chunks = _segments[message.messageId] ?? [text];
                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 5),
                        child: Row(
                          mainAxisAlignment: isUser
                              ? MainAxisAlignment.end
                              : MainAxisAlignment.start,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (!isUser) ...[
                              AsOneAvatar.assistant(
                                imagePath: avatar,
                                name: name,
                                size: 36,
                                borderRadius: 10,
                              ),
                              const SizedBox(width: 4),
                            ],
                            Flexible(
                              child: Column(
                                crossAxisAlignment: isUser
                                    ? CrossAxisAlignment.end
                                    : CrossAxisAlignment.start,
                                children: [
                                  if (!isUser)
                                    Padding(
                                      padding: const EdgeInsets.only(
                                        left: 6,
                                        bottom: 4,
                                      ),
                                      child: Text(
                                        name,
                                        style: Theme.of(
                                          context,
                                        ).textTheme.labelSmall,
                                      ),
                                    ),
                                  for (final (index, chunk) in chunks.indexed)
                                    GestureDetector(
                                      onLongPress: () =>
                                          _changeMessage(message),
                                      onTap: () => _changeMessage(message),
                                      child: Container(
                                        constraints: BoxConstraints(
                                          maxWidth:
                                              MediaQuery.sizeOf(context).width *
                                              .69,
                                        ),
                                        margin: const EdgeInsets.only(
                                          bottom: 5,
                                        ),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 10,
                                        ),
                                        decoration: BoxDecoration(
                                          color: isUser
                                              ? AsOneTheme.userBubble
                                              : AsOneTheme.aiBubble,
                                          borderRadius: BorderRadius.circular(
                                            16,
                                          ),
                                          boxShadow: const [
                                            BoxShadow(
                                              color: Color(0x10000000),
                                              blurRadius: 4,
                                              offset: Offset(0, 1),
                                            ),
                                          ],
                                        ),
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            if (index == 0)
                                              for (final a
                                                  in message.attachments)
                                                if (a.mimeType == 'audio/wav')
                                                  TextButton.icon(
                                                    onPressed: () async {
                                                      try {
                                                        final bytes = await _core!
                                                            .repository
                                                            .readAttachmentBytes(
                                                              a.id,
                                                            );
                                                        if (mounted &&
                                                            bytes != null) {
                                                          await _voice.play(
                                                            bytes,
                                                            recording: true,
                                                          );
                                                        }
                                                      } catch (_) {
                                                        if (mounted) {
                                                          setState(
                                                            () => _error =
                                                                '录音不可用',
                                                          );
                                                        }
                                                      }
                                                    },
                                                    icon: const Icon(
                                                      Icons.play_arrow,
                                                    ),
                                                    label: const Text('播放语音'),
                                                  )
                                                else if (a.mimeType?.startsWith(
                                                      'image/',
                                                    ) ==
                                                    true)
                                                  _GroupPhoto(
                                                    key: ValueKey(a.id),
                                                    core: _core!,
                                                    id: a.id,
                                                  )
                                                else
                                                  Text(a.sourceUrl ?? a.name),

                                            Text(chunk),
                                          ],
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            if (isUser) ...[
                              const SizedBox(width: 4),
                              const AsOneAvatar(
                                imagePath: '',
                                size: 36,
                                borderRadius: 10,
                                fallbackIcon: Icons.person,
                                fallbackColor: AsOneTheme.accent,
                                backgroundColor: AsOneTheme.cardBg,
                              ),
                            ],
                          ],
                        ),
                      );
                    },
                  ),
          ),
          Padding(
            key: const Key('group-speaker-strip'),
            padding: const EdgeInsets.symmetric(horizontal: 11),
            child: SizedBox(
              height: 48,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  for (final member in _assistantNames.entries)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: ActionChip(
                        avatar: AsOneAvatar.assistant(
                          imagePath: _avatar(member.key),
                          name: member.value,
                          size: 24,
                          borderRadius: 7,
                        ),
                        label: Text(member.value),
                        labelStyle: Theme.of(context).textTheme.labelMedium,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        onPressed: _sending ? null : () => _mention(member.key),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (_attachments.isNotEmpty)
            PendingChatAttachments(
              attachments: _attachments,
              onRemove: (item) {
                if (!_sending) setState(() => _attachments.remove(item));
              },
            ),
          AsOneChatInputBar(
            key: const Key('community-group-composer'),
            controller: _composer,
            busy: _sending,
            voiceEnabled: !_loading,
            attachmentMenuOpen: _shortcuts,
            hasPendingAttachments: _attachments.isNotEmpty,
            onSend: () => _send(_composer.text),
            onStop: () async {
              _transcript?.cancel();
              await _core?.groupRoundEngine.stop(room.roomId);
            },
            onAdd: () {
              if (!_sending) {
                FocusScope.of(context).unfocus();
                setState(() => _shortcuts = !_shortcuts);
              }
            },
            onInputTap: () {
              if (_shortcuts) setState(() => _shortcuts = false);
            },
            onVoiceStart: _startRecording,
            onVoiceFinish: () => _finishRecording(true),
            onVoiceToText: () => _finishRecording(false),
            onVoiceCancel: _voice.cancel,
            onVoiceAmplitude: _voice.level,
            addButtonKey: _add,
          ),
          if (_shortcuts) ChatShortcuts(group: true, onAction: _shortcut),
        ],
      ),
    );
  }
}

class _GroupCreatePage extends StatefulWidget {
  const _GroupCreatePage({required this.assistants});

  final List<Assistant> assistants;

  @override
  State<_GroupCreatePage> createState() => __GroupCreatePageState();
}

class __GroupCreatePageState extends State<_GroupCreatePage> {
  final List<String> _selected = [];
  bool _saving = false;

  Future<void> _create() async {
    if (_selected.length < 2) return _toast('请至少选择两名助手');
    setState(() => _saving = true);
    try {
      final names = _selected.map((id) {
        return widget.assistants.firstWhere((item) => item.id == id).name;
      });
      final room = await (OpenCoreBinding.instance as PublicCore).groupChat
          .createAssistantRoom(
            title: '${names.join(',')},用户',
            participantAssistantIds: _selected,
          );
      if (!mounted) return;
      Navigator.of(context).pop(room);
    } catch (_) {
      if (mounted) _toast('群聊创建失败，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _toast(String text) => AsOneToast.show(context, text);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      appBar: const AsOneAppBar(title: '新建群聊'),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const AsOneSectionTitle('选择助手', subtitle: '至少选择两名，选中顺序即发言顺序'),
          AsOneSurface(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                for (
                  var index = 0;
                  index < widget.assistants.length;
                  index++
                ) ...[
                  Builder(
                    builder: (context) {
                      final assistant = widget.assistants[index];
                      final selected = _selected.contains(assistant.id);
                      return CheckboxListTile(
                        value: selected,
                        selected: selected,
                        activeColor: AsOneTheme.accent,
                        secondary: AsOneAvatar.assistant(
                          imagePath: assistant.avatar,
                          name: assistant.name,
                          size: 42,
                          borderRadius: 12,
                        ),
                        title: Text(
                          assistant.name,
                          style: Theme.of(context).textTheme.titleSmall!,
                        ),
                        subtitle: Text(
                          assistant.mainModel.isEmpty
                              ? '未绑定模型'
                              : assistant.mainModel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onChanged: (value) => setState(() {
                          if (value == true) {
                            _selected.add(assistant.id);
                          } else {
                            _selected.remove(assistant.id);
                          }
                        }),
                      );
                    },
                  ),
                  if (index < widget.assistants.length - 1)
                    const Divider(height: 1, indent: 70, endIndent: 14),
                ],
              ],
            ),
          ),
          const SizedBox(height: 10),
          Text(
            '创建后可以在群聊设置中调整发言顺序。',
            style: Theme.of(context).textTheme.labelMedium!,
          ),
          const SizedBox(height: 20),
          AsOneButton(
            label: '创建群聊',
            expand: true,
            loading: _saving,
            onPressed: _saving ? null : _create,
          ),
        ],
      ),
    );
  }
}

class _GroupPhoto extends StatefulWidget {
  const _GroupPhoto({super.key, required this.core, required this.id});
  final PublicCore core;
  final String id;
  @override
  State<_GroupPhoto> createState() => _GroupPhotoState();
}

class _GroupPhotoState extends State<_GroupPhoto> {
  late final bytes = widget.core.repository.readAttachmentBytes(widget.id);
  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: bytes,
    builder: (context, snapshot) {
      final data = snapshot.data;
      if (data == null) return const Icon(Icons.image_outlined);
      return InkWell(
        onTap: () => showDialog<void>(
          context: context,
          builder: (_) =>
              Dialog(child: InteractiveViewer(child: Image.memory(data))),
        ),
        child: Image.memory(
          data,
          height: 140,
          cacheWidth: 480,
          errorBuilder: (_, error, stack) =>
              const Icon(Icons.broken_image_outlined),
        ),
      );
    },
  );
}

class _GroupSettings extends StatefulWidget {
  const _GroupSettings({
    required this.room,
    required this.names,
    required this.core,
  });
  final GroupRoom room;
  final Map<String, String> names;
  final PublicCore core;
  @override
  State<_GroupSettings> createState() => _GroupSettingsState();
}

class _GroupSettingsState extends State<_GroupSettings> {
  late final _title = TextEditingController(text: widget.room.title);
  late final _instruction = TextEditingController(
    text: widget.room.roomInstruction,
  );
  late final _order = widget.names.keys.toList();
  late bool _sequential = widget.room.sequentialEnabled;
  bool _saving = false;
  @override
  void dispose() {
    _title.dispose();
    _instruction.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    if (_title.text.trim().isEmpty) {
      AsOneToast.show(context, '群名称不能为空');
      return;
    }
    setState(() => _saving = true);
    try {
      await widget.core.groupRooms.updateSettings(
        roomId: widget.room.roomId,
        title: _title.text.trim(),
        roomInstruction: _instruction.text.trim(),
        sequentialEnabled: _sequential,
        manualMentionEnabled: true,
        participantOrder: List.of(_order),
      );
      if (mounted) Navigator.pop(context, true);
    } catch (_) {
      if (mounted) {
        setState(() => _saving = false);
        AsOneToast.show(context, '保存失败，请重试');
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AsOneAppBar(
      title: '群聊设置',
      actions: [
        AsOneButton(
          label: '保存',
          tone: AsOneButtonTone.ghost,
          onPressed: _saving ? null : _save,
        ),
      ],
    ),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const AsOneSectionTitle('基本信息'),
        AsOneSurface(
          child: Column(
            children: [
              TextField(
                controller: _title,
                decoration: const InputDecoration(labelText: '群名称'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _instruction,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: '群规则',
                  alignLabelWithHint: true,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        const AsOneSectionTitle('成员与发言', subtitle: '长按并拖动成员可调整固定发言顺序'),
        AsOneSurface(
          padding: EdgeInsets.zero,
          child: Column(
            children: [
              SizedBox(
                height: _order.length * 56,
                child: ReorderableListView(
                  physics: const NeverScrollableScrollPhysics(),
                  onReorderItem: (oldIndex, newIndex) => setState(() {
                    _order.insert(newIndex, _order.removeAt(oldIndex));
                  }),
                  children: [
                    for (final id in _order)
                      ListTile(
                        key: ValueKey(id),
                        leading: const Icon(Icons.drag_handle),
                        title: Text(
                          widget.names[id]!,
                          style: Theme.of(context).textTheme.titleSmall!,
                        ),
                      ),
                  ],
                ),
              ),
              const Divider(height: 1, indent: 14, endIndent: 14),
              SwitchListTile(
                title: const Text('顺序发言'),
                subtitle: const Text('关闭后由用户点名选择发言助手'),
                value: _sequential,
                onChanged: (v) => setState(() => _sequential = v),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
      ],
    ),
  );
}
