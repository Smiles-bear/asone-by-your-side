import 'package:flutter/material.dart';
import 'package:asone_contracts/asone_contracts.dart';
import 'widgets/asone_surface.dart';
import 'community_services.dart';

class CommunityConversationSettings extends StatefulWidget {
  const CommunityConversationSettings({super.key, required this.assistant});
  final Assistant assistant;
  @override
  State<CommunityConversationSettings> createState() => _ConversationState();
}

class _ConversationState extends State<CommunityConversationSettings> {
  late final _contextWindowController = TextEditingController(
    text: widget.assistant.contextWindow.toString(),
  );
  late final _maxOutputTokensController = TextEditingController(
    text: widget.assistant.maxOutputTokens.toString(),
  );
  final _contextWindowFocusNode = FocusNode();
  final _maxOutputTokensFocusNode = FocusNode();
  late String _replyMode = widget.assistant.replyMode;
  late bool _timestamps = widget.assistant.timestampsEnabled == 1;
  late final services = CommunityServices(widget.assistant.id);
  String? _mode;
  bool _autoplay = false, _saving = false, _ready = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final mode = await services.speechMode;
      final play = await services.autoPlay;
      final enabled = await services.read(ServiceKind.speech) != null;
      if (mounted) {
        setState(() {
          _ready = enabled;
          _mode = enabled ? mode : 'text';
          _autoplay = play;
        });
      }
    } catch (_) {
      if (mounted) _warn('无法读取语音配置');
    }
  }

  @override
  void dispose() {
    _contextWindowFocusNode.dispose();
    _maxOutputTokensFocusNode.dispose();
    _contextWindowController.dispose();
    _maxOutputTokensController.dispose();
    super.dispose();
  }

  void _warn(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  Future<void> _save() async {
    if (_saving) return;
    final window = int.tryParse(_contextWindowController.text.trim());
    final tokens = int.tryParse(_maxOutputTokensController.text.trim());
    if (window == null || window < 1) {
      _warn('上下文窗口必须是正整数');
      return;
    }
    if (tokens == null || tokens < 1) {
      _warn('最大输出 Token 必须是正整数');
      return;
    }
    setState(() => _saving = true);
    try {
      if (_ready && _mode != null) {
        await services.setSpeechMode(_mode!);
        await services.setAutoPlay(_autoplay);
      }
      final updated = await OpenCoreBinding.instance.assistants
          .updateAssistant(widget.assistant.id, {
            'context_window': window,
            'max_output_tokens': tokens,
            'reply_mode': _replyMode,
            'timestamps_enabled': _timestamps ? 1 : 0,
          });
      if (mounted) Navigator.of(context).pop(updated);
    } catch (_) {
      if (mounted) {
        setState(() => _saving = false);
        _warn('保存失败，请重试');
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope<Assistant>(
    canPop: false,
    onPopInvokedWithResult: (popped, result) {
      if (!popped) _save();
    },
    child: Scaffold(
      appBar: AppBar(
        title: const Text('对话设置'),
        actions: [
          TextButton(
            onPressed: _saving ? null : _save,
            child: const Text('完成'),
          ),
        ],
      ),
      body: AbsorbPointer(
        absorbing: _saving,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _SettingsSection(
              children: [
                SwitchListTile(
                  title: const Text('消息时间戳'),
                  value: _timestamps,
                  onChanged: (v) => setState(() => _timestamps = v),
                ),
                const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '上下文窗口',
                        style: TextStyle(fontWeight: FontWeight.w500),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: _contextWindowController,
                        focusNode: _contextWindowFocusNode,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          hintText: '默认 100000',
                          suffixText: 'tokens',
                          isDense: true,
                        ),
                        onTapOutside: (event) {
                          _contextWindowFocusNode.unfocus();
                        },
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '控制聊天时可携带的历史内容量。建议保持默认。',
                        style: Theme.of(context).textTheme.labelMedium!,
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '单次回复长度上限（Token）',
                        style: TextStyle(fontWeight: FontWeight.w500),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: _maxOutputTokensController,
                        focusNode: _maxOutputTokensFocusNode,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          hintText: '默认 8192',
                          suffixText: 'tokens',
                          isDense: true,
                        ),
                        onTapOutside: (event) {
                          _maxOutputTokensFocusNode.unfocus();
                        },
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Token 是模型计算内容长度的单位，不等于汉字数。这里只限制最长能回复多少，设大不代表每次都会写满。',
                        style: Theme.of(context).textTheme.labelMedium!,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            _SettingsSection(
              children: [
                const ListTile(
                  title: Text('回复分段'),
                  subtitle: Text(
                    '完整回复放在一个气泡里；连续消息由助手分多条发送。群聊也沿用这位助手的设置，修改后从新回复开始生效。',
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'complete', label: Text('完整回复')),
                      ButtonSegment(value: 'continuous', label: Text('连续消息')),
                    ],
                    selected: {_replyMode},
                    onSelectionChanged: (value) =>
                        setState(() => _replyMode = value.first),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            _SettingsSection(
              children: [
                const ListTile(title: Text('语音回复')),
                if (!_ready)
                  const ListTile(subtitle: Text('请先在语音合成中配置服务和音色。'))
                else ...[
                  ListTile(
                    title: const Text('回复形式'),
                    subtitle: const Text('选择语音时，将回复文字发给本助手的语音合成服务。'),
                    trailing: DropdownButton<String>(
                      value: _mode,
                      items: const [
                        DropdownMenuItem(value: 'text', child: Text('仅文字')),
                        DropdownMenuItem(value: 'voice', child: Text('仅语音')),
                        DropdownMenuItem(
                          value: 'voice_text',
                          child: Text('语音和文字'),
                        ),
                        DropdownMenuItem(value: 'auto', child: Text('跟随输入')),
                      ],
                      onChanged: (v) => setState(() => _mode = v),
                    ),
                  ),
                  SwitchListTile(
                    title: const Text('自动播放'),
                    value: _autoplay,
                    onChanged: _mode == 'text'
                        ? null
                        : (v) => setState(() => _autoplay = v),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    ),
  );
}

class _SettingsSection extends StatelessWidget {
  final List<Widget> children;

  const _SettingsSection({required this.children});

  @override
  Widget build(BuildContext context) {
    return AsOneSurface(
      padding: EdgeInsets.zero,
      child: Column(children: children),
    );
  }
}
