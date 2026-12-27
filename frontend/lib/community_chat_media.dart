part of 'community_chat_page.dart';

extension _ChatMedia on _CommunityChatPageState {
  Future<bool> _confirm(String title, String details, String button) async {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return false;
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(title),
            scrollable: true,
            content: SelectableText(details),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(button),
              ),
            ],
          ),
        ) ==
        true;
  }

  Future<bool> _approveTool(String name, String destination, String args) =>
      _confirm(
        '允许本次工具调用？',
        '$name\n$destination\n\n$args\n\n执行结果会发给当前聊天模型。',
        '仅允许这次',
      );

  Future<ServiceProfile?> _profile(ServiceKind kind) async {
    final assistant = _assistant;
    if (assistant == null || _sending || _activity != null) return null;
    try {
      final store = CommunityServices(assistant.id);
      final current = kind == ServiceKind.transcript
          ? await store.recognition()
          : await store.read(kind);
      if (!mounted || _sending || _activity != null) return null;
      if (current != null) return current;
      if (await _confirm(
            '配置${kind.label}',
            '请先为${assistant.name}设置${kind.label}接口，第三方服务可能收费。',
            '去配置',
          ) &&
          mounted) {
        await openAssistantServices(context, assistant);
      }
    } catch (_) {
      if (mounted) _toast('服务配置读取失败，请重新设置');
    }
    return null;
  }

  Future<void> _runMedia(
    String label,
    Future<void> Function(CancelToken) run,
  ) async {
    if (!mounted || _activity != null || _sending) return;
    final token = _cancelToken = CancelToken();
    _showActivity(label);
    try {
      await run(token);
    } catch (error) {
      if (mounted && !token.isCancelled) {
        _toast(error is MediaFailure ? error.message : '服务未完成，请检查配置和返回格式');
      }
    } finally {
      if (identical(_cancelToken, token)) {
        _cancelToken = null;
        _showActivity(null);
      }
    }
  }

  Future<void> _replay(String id) async {
    final core = OpenCoreBinding.instance;
    if (core is! PublicCore) return;
    await _runMedia('正在播放语音', (cancel) async {
      final data = await core.repository.readAttachmentBytes(id);
      if (data == null) throw const MediaFailure('录音文件不可用');
      if (mounted && !cancel.isCancelled) {
        await _voice.play(data, recording: true);
      }
    });
  }

  Future<void> _speak(String text) async {
    final profile = await _profile(ServiceKind.speech);
    if (profile == null || !mounted) return;
    await _runMedia('正在合成语音', (cancel) async {
      final audio = await _media.speech(profile, text, cancel);
      if (!mounted || cancel.isCancelled) return;
      _showActivity('正在朗读');
      await _voice.play(audio);
    });
  }

  Future<bool> _startRecording() async {
    final profile = await _profile(ServiceKind.transcript);
    if (profile == null || !mounted) return false;
    try {
      _recordingProfile = profile;
      final started = await _voice.start();
      return started && mounted && _recordingProfile == profile;
    } catch (error) {
      _recordingProfile = null;
      if (mounted) {
        _toast(error is MediaFailure ? error.message : '无法启动录音，请检查麦克风权限');
      }
      return false;
    }
  }

  Future<void> _cancelRecording() async {
    _recordingProfile = null;
    await _voice.cancel();
    await _voice.stop();
  }

  Future<void> _finishRecording({required bool send}) async {
    final profile = _recordingProfile;
    _recordingProfile = null;
    if (profile == null || !mounted) return;
    String? text;
    String? voiceId;
    await _runMedia('正在转写', (cancel) async {
      final result = await _voice.finish((file) async {
        final value = await _media.transcribe(profile, file, cancel);
        final core = OpenCoreBinding.instance;
        if (send &&
            mounted &&
            !cancel.isCancelled &&
            core is PublicCore &&
            _conversation != null) {
          voiceId =
              await persistUserAttachments(core, _conversation!.id, value, [
                PendingChatAttachment(
                  kind: 'voice',
                  name: '语音.wav',
                  path: file.path,
                  mimeType: 'audio/wav',
                ),
              ]);
        }
        return value;
      });
      if (!cancel.isCancelled) text = result;
    });
    if (!mounted || text == null) return;
    if (send) {
      await _send(transcript: text, sourceId: voiceId);
    } else {
      final updated = _composer.text + text!;
      _composer.value = TextEditingValue(
        text: updated,
        selection: TextSelection.collapsed(offset: updated.length),
      );
    }
  }

  Future<void> _generateImage({
    MessageContract? original,
    bool edit = false,
  }) async {
    final core = OpenCoreBinding.instance;
    final conversation = _conversation;
    if (conversation == null || core is! PublicCore || _service == null) {
      _toast('请先创建对话并配置聊天模型');
      return;
    }
    final profile = await _profile(ServiceKind.image);
    if (profile == null || !mounted) return;
    File? reference;
    if (edit && original != null) {
      reference = await readGeneratedImage(
        core.database,
        original.id,
        original.attachments.first.id,
      );
      if (!mounted) return;
      if (reference == null || !await reference.exists()) {
        if (mounted) _toast('原图不可用');
        return;
      }
      if (!mounted) return;
    }
    final request = await showModalBottomSheet<(String, String, File?)>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (_) => _ImageRequest(
        profile: profile,
        initial:
            original?.content.replaceFirst('[对话生图] ', '') ?? _composer.text,
        reference: reference,
      ),
    );
    if (request == null || !mounted) return;
    await _runMedia('正在生成图片', (cancel) async {
      final bytes = await _media.generate(
        profile,
        request.$1,
        request.$2,
        cancel,
        reference: request.$3,
        approveDownload: (host) =>
            _confirm('下载生成的图片？', '从 $host 下载图片，保存在本机。', '下载'),
      );
      if (cancel.isCancelled || !mounted) return;
      await saveGeneratedImage(
        core.messages,
        conversation.id,
        request.$1,
        bytes,
        cancel,
      );
      if (!mounted || cancel.isCancelled) return;
      if (_composer.text.trim() == request.$1) _composer.clear();
      await _reloadMessages();
      _scrollToBottom();
    });
  }
}

class _ImageRequest extends StatefulWidget {
  const _ImageRequest({
    required this.profile,
    required this.initial,
    this.reference,
  });
  final File? reference;
  final ServiceProfile profile;
  final String initial;
  @override
  State<_ImageRequest> createState() => _ImageRequestState();
}

class _ImageRequestState extends State<_ImageRequest> {
  late final prompt = TextEditingController(text: widget.initial);
  String size = '';
  late File? reference = widget.reference;
  Future<void> _pick() async {
    try {
      final images = await pickChatAttachments(context, ChatShortcut.image);
      if (images.isEmpty) return;
      await checkPendingFiles([images.first]);
      if (mounted) setState(() => reference = File(images.first.path!));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('请重新选择参考图')));
      }
    }
  }

  @override
  void dispose() {
    prompt.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: EdgeInsets.fromLTRB(
      20,
      20,
      20,
      MediaQuery.viewInsetsOf(context).bottom + 24,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('对话生图', style: AsOneTheme.sectionTitleStyle),
        const SizedBox(height: 8),
        Text(
          '${widget.profile.model} · ${widget.profile.endpoint.host}\n将发送画面描述，服务商可能收费。',
          style: AsOneTheme.captionStyle,
        ),
        const SizedBox(height: 16),
        TextField(
          controller: prompt,
          minLines: 3,
          maxLines: 6,
          maxLength: 4000,
          onChanged: (_) => setState(() {}),
          decoration: const InputDecoration(
            hintText: '描述想生成的画面',
            border: OutlineInputBorder(),
          ),
        ),
        if (reference == null)
          OutlinedButton.icon(
            onPressed: _pick,
            icon: const Icon(Icons.add_photo_alternate_outlined),
            label: const Text('添加参考图'),
          )
        else
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Image.file(
              reference!,
              width: 58,
              height: 58,
              cacheWidth: 160,
              errorBuilder: (_, error, stack) => const Icon(Icons.broken_image),
            ),
            title: const Text('参考图'),
            subtitle: const Text('将上传到当前生图服务，需要模型支持图片编辑。'),
            onTap: _pick,
            trailing: IconButton(
              onPressed: () => setState(() => reference = null),
              icon: const Icon(Icons.close),
            ),
          ),
        DropdownButtonFormField<String>(
          initialValue: size,
          decoration: const InputDecoration(labelText: '图片尺寸'),
          items: const [
            DropdownMenuItem(value: '', child: Text('模型默认')),
            DropdownMenuItem(
              value: '1024x1024',
              child: Text('正方形 · 1024 × 1024'),
            ),
            DropdownMenuItem(
              value: '1536x1024',
              child: Text('横图 · 1536 × 1024'),
            ),
            DropdownMenuItem(
              value: '1024x1536',
              child: Text('竖图 · 1024 × 1536'),
            ),
          ],
          onChanged: (value) => setState(() => size = value ?? ''),
        ),
        const SizedBox(height: 16),
        FilledButton(
          onPressed:
              prompt.text.trim().isEmpty || prompt.text.trim().length > 4000
              ? null
              : () => Navigator.pop(context, (
                  prompt.text.trim(),
                  size,
                  reference,
                )),
          child: Text(reference == null ? '生成图片' : '修改图片'),
        ),
      ],
    ),
  );
}

class _StoredImage extends StatefulWidget {
  const _StoredImage({required this.messageId, required this.attachmentId});
  final String messageId;
  final String attachmentId;
  @override
  State<_StoredImage> createState() => _StoredImageState();
}

class _StoredImageState extends State<_StoredImage> {
  Future<File?> _load() async {
    final core = OpenCoreBinding.instance;
    if (core is! PublicCore) return null;
    return readGeneratedImage(
      core.database,
      widget.messageId,
      widget.attachmentId,
    );
  }

  late Future<File?> file = _load();
  @override
  void didUpdateWidget(covariant _StoredImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.messageId != widget.messageId ||
        oldWidget.attachmentId != widget.attachmentId) {
      file = _load();
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<File?>(
    future: file,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return const LinearProgressIndicator();
      }
      final image = snapshot.data;
      if (image == null) return const Text('图片不可用');
      return InkWell(
        onTap: () => showDialog<void>(
          context: context,
          builder: (context) => Dialog.fullscreen(
            child: Scaffold(
              appBar: AppBar(title: const Text('查看图片')),
              body: Center(
                child: InteractiveViewer(
                  maxScale: 5,
                  child: Image.file(
                    image,
                    errorBuilder: (_, _, _) => const Text('图片不可用'),
                  ),
                ),
              ),
            ),
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: Image.file(
            image,
            cacheWidth: 640,
            errorBuilder: (_, _, _) => const Text('图片不可用'),
          ),
        ),
      );
    },
  );
}
