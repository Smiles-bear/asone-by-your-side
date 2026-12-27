import 'dart:convert';
import 'package:asone_contracts/asone_contracts.dart';
import 'services/model_endpoint.dart';
import 'theme/asone_theme.dart';
import 'widgets/asone_app_bar.dart';
import 'widgets/asone_feedback.dart';
import 'widgets/asone_surface.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'community_recognition.dart';
import 'community_voice.dart';

import 'community_services.dart';
import 'community_media.dart';
import 'community_tools.dart';
import 'mcp/mcp_client.dart';

Widget communityServiceBuilder(BuildContext context) =>
    const CommunityServicePicker();

class CommunityServicePicker extends StatefulWidget {
  const CommunityServicePicker({super.key});
  @override
  State<CommunityServicePicker> createState() => _PickerState();
}

class _PickerState extends State<CommunityServicePicker> {
  late final _assistants = OpenCoreBinding.instance.assistants.getAssistants();

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: const AsOneAppBar(title: '语音、生图与工具', subtitle: '选择要配置的助手'),
    body: FutureBuilder(
      future: _assistants,
      builder: (context, snapshot) {
        if (snapshot.hasError) return const Center(child: Text('无法读取助手，请稍后重试'));
        if (!snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final list = snapshot.data!;
        if (list.isEmpty) return const Center(child: Text('请先在「助手」页创建助手'));
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            AsOneSurface(
              child: Column(
                children: [
                  for (final assistant in list)
                    ListTile(
                      leading: const Icon(Icons.person_outline),
                      title: Text(assistant.name),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => openAssistantServices(context, assistant),
                    ),
                ],
              ),
            ),
          ],
        );
      },
    ),
  );
}

Future<void> openAssistantServices(BuildContext context, Assistant assistant) =>
    Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => CommunityServicePage(assistant: assistant),
      ),
    );

class CommunityServicePage extends StatefulWidget {
  const CommunityServicePage({super.key, required this.assistant});
  final Assistant assistant;
  @override
  State<CommunityServicePage> createState() => _ServicesState();
}

class _ServicesState extends State<CommunityServicePage> {
  late final store = CommunityServices(widget.assistant.id);
  final profiles = <ServiceKind, ServiceProfile?>{};
  List<ServiceProfile> servers = [];
  bool basic = false;
  bool _local = false;
  CancelToken? _install;
  double? _progress;
  @override
  void dispose() {
    _install?.cancel();
    super.dispose();
  }

  Future<void> _toggleLocal(bool enabled) async {
    if (_install != null) return;
    try {
      if (enabled && !await CommunityRecognition.ready()) {
        if (!mounted) return;
        final method = await showDialog<String>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('安装本地语音识别'),
            scrollable: true,
            content: const Text(
              'SenseVoice 支持中文、粤语、英语、日语和韩语。首次需要约 163 MB 的资源包，请预留至少 450 MB 空间。可从 GitHub 下载，也可以选择已下载的 2024-07-17 版 int8 原始 .tar.bz2 文件。安装后其他助手也可启用。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, 'file'),
                child: const Text('导入资源包'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, 'download'),
                child: const Text('下载并安装'),
              ),
            ],
          ),
        );
        if (method == null || !mounted) return;
        String? source;
        if (method == 'file') {
          final picked = await FilePicker.pickFiles(withData: false);
          source = picked?.files.single.path;
          if (source == null || !mounted) return;
        }
        final cancel = CancelToken();
        setState(() {
          _install = cancel;
          _progress = 0;
        });
        await CommunityRecognition.install(cancel, (p) {
          if (mounted) setState(() => _progress = p);
        }, source: source);
        if (!mounted || cancel.isCancelled) return;
      }
      await store.setLocal(enabled);
      if (mounted) setState(() => _local = enabled);
    } catch (_) {
      if (mounted && _install?.isCancelled != true) {
        AsOneToast.show(context, '安装失败，请检查空间和网络，或导入正确的资源包');
      }
    } finally {
      if (mounted) setState(() => _install = null);
    }
  }

  bool loading = true;
  bool failed = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      basic = await store.basicTools;
      _local = await store.localEnabled;
      servers = await store.mcpProfiles();
      for (final kind in ServiceKind.values) {
        profiles[kind] = await store.read(kind);
      }
      failed = false;
    } catch (_) {
      failed = true;
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> _edit(ServiceKind kind, [ServiceProfile? server]) async {
    final done = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => _ServiceEditor(
          store: store,
          kind: kind,
          initial: kind == ServiceKind.mcp ? server : profiles[kind],
        ),
      ),
    );
    if (done == true && mounted) await _load();
  }

  Widget _tile(ServiceKind kind, IconData icon, String hint) {
    final profile = profiles[kind];
    return ListTile(
      leading: Icon(icon),
      title: Text(kind.label),
      subtitle: Text(
        profile == null
            ? hint
            : kind == ServiceKind.mcp
            ? '${profile.endpoint.host} · 已授权 ${profile.tools.length} 项'
            : '${profile.model} · ${profile.endpoint.host}',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => _edit(kind),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AsOneAppBar(title: '语音、生图与工具', subtitle: widget.assistant.name),
    body: loading
        ? const Center(child: CircularProgressIndicator())
        : failed
        ? Center(
            child: TextButton(onPressed: _load, child: const Text('读取失败，点击重试')),
          )
        : ListView(
            padding: const EdgeInsets.all(16),
            children: [
              const AsOneSectionTitle('语音服务'),
              AsOneSurface(
                child: Column(
                  children: [
                    _tile(
                      ServiceKind.speech,
                      Icons.volume_up_outlined,
                      '长按回复，选择「朗读」',
                    ),
                    _tile(
                      ServiceKind.transcript,
                      Icons.mic_none,
                      '按住说话，可转为文字草稿',
                    ),
                    SwitchListTile(
                      title: const Text('本地语音识别'),
                      value: _local,
                      onChanged: _install != null ? null : _toggleLocal,
                      subtitle: Text(
                        _local
                            ? '使用 SenseVoice，录音留在本机，仅发送文字。关闭后使用自配转写接口。'
                            : '使用设备识别，启用后优先于联网转写。',
                      ),
                    ),
                    if (_install != null) ...[
                      LinearProgressIndicator(value: _progress),
                      ListTile(
                        title: Text(
                          _progress == null
                              ? '校验并安装识别资源'
                              : '正在下载 ${(_progress! * 100).floor()}%',
                        ),
                        trailing: TextButton(
                          onPressed: () => _install?.cancel(),
                          child: const Text('取消'),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 18),
              const AsOneSectionTitle('图片服务'),
              AsOneSurface(
                child: _tile(
                  ServiceKind.image,
                  Icons.image_outlined,
                  '在单聊的「＋」菜单中生成图片',
                ),
              ),
              const SizedBox(height: 18),
              const AsOneSectionTitle('工具权限'),
              AsOneSurface(
                child: Column(
                  children: [
                    SwitchListTile(
                      title: const Text('基础工具'),
                      value: basic,
                      subtitle: const Text(
                        '时间、当前单聊、共同群聊、联网搜索和语音回复。搜索和语音需逐次确认。',
                      ),
                      onChanged: (value) async {
                        try {
                          await store.enableBasic(value);
                          if (mounted) setState(() => basic = value);
                        } catch (_) {
                          if (context.mounted) {
                            AsOneToast.show(context, '保存失败，请重试');
                          }
                        }
                      },
                    ),
                    for (final server in servers)
                      ListTile(
                        leading: const Icon(Icons.extension_outlined),
                        title: Text(
                          server.model.isEmpty ? server.address : server.model,
                        ),
                        subtitle: Text(
                          server.enabled
                              ? '已授权 ${server.tools.length} 项工具'
                              : '已关闭 · 点击配置',
                        ),
                        trailing: server.tools.isEmpty
                            ? null
                            : Switch(
                                value: server.enabled,
                                onChanged: (enabled) async {
                                  try {
                                    final updated = ServiceProfile.fromJson(
                                      ServiceKind.mcp,
                                      {...server.toJson(), 'enabled': enabled},
                                    );
                                    await store.save(updated);
                                    if (mounted) await _load();
                                  } catch (_) {
                                    if (context.mounted) {
                                      AsOneToast.show(context, '修改失败，请重试');
                                    }
                                  }
                                },
                              ),
                        onTap: () => _edit(ServiceKind.mcp, server),
                      ),
                    ListTile(
                      leading: const Icon(Icons.add),
                      title: Text(servers.isEmpty ? '自配 MCP' : '添加 MCP 服务'),
                      onTap: () => _edit(ServiceKind.mcp),
                    ),
                    ListTile(
                      leading: const Icon(Icons.data_object),
                      title: const Text('粘贴 JSON'),
                      onTap: () async {
                        final count = await Navigator.push<int>(
                          context,
                          MaterialPageRoute(
                            builder: (_) => _McpImport(store: store),
                          ),
                        );
                        if (count == null || !context.mounted) return;
                        AsOneToast.show(context, '已导入 $count 个 MCP，当前均为关闭状态');
                        await _load();
                      },
                    ),
                  ],
                ),
              ),
              const Padding(
                padding: EdgeInsets.all(12),
                child: Text(
                  '服务按助手分别设置。群聊可选用成员的语音转写服务。第三方服务可能收费。密钥保存在本机安全存储中。',
                  style: AsOneTheme.captionStyle,
                ),
              ),
            ],
          ),
  );
}

class _McpImport extends StatefulWidget {
  const _McpImport({required this.store});
  final CommunityServices store;
  @override
  State<_McpImport> createState() => _McpImportState();
}

class _McpImportState extends State<_McpImport> {
  final _controller = TextEditingController();
  List<ServiceProfile> items = [];
  bool busy = false;
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _process() async {
    final source = _controller.text;
    setState(() => busy = true);
    try {
      if (items.isEmpty) {
        final parsed = CommunityServices.previewMcp(source);
        setState(() => items = parsed);
      } else {
        final count = await widget.store.importMcp(source);
        if (mounted) Navigator.pop(context, count);
      }
    } catch (_) {
      if (mounted) {
        AsOneToast.show(context, '请检查 mcpServers 格式、请求头和 HTTP 服务地址');
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: const AsOneAppBar(title: '粘贴 JSON'),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          key: const Key('mcp-json-input'),
          controller: _controller,
          minLines: 8,
          maxLines: 18,
          enabled: !busy,
          autocorrect: false,
          enableSuggestions: false,
          onChanged: (_) => setState(() => items = []),
          decoration: const InputDecoration(
            labelText: 'MCP JSON 配置',
            hintText: '{"mcpServers":{"示例":{"url":"https://example.org/mcp"}}}',
          ),
        ),
        const SizedBox(height: 12),
        const Text('仅导入 Streamable HTTP 服务。重名、重复地址不会覆盖。导入后需要连接并选择工具。'),
        for (final item in items)
          ListTile(title: Text(item.model), subtitle: Text(item.address)),
        FilledButton(
          onPressed: busy ? null : _process,
          child: Text(items.isEmpty ? '解析配置' : '确认导入'),
        ),
      ],
    ),
  );
}

class _ServiceEditor extends StatefulWidget {
  const _ServiceEditor({required this.store, required this.kind, this.initial});
  final CommunityServices store;
  final ServiceKind kind;
  final ServiceProfile? initial;
  @override
  State<_ServiceEditor> createState() => _EditorState();
}

class _EditorState extends State<_ServiceEditor> {
  late final address = TextEditingController(text: widget.initial?.address);
  late final token = TextEditingController(text: widget.initial?.key);
  late final headers = TextEditingController(
    text: widget.initial?.extraHeaders.isNotEmpty == true
        ? jsonEncode(widget.initial!.extraHeaders)
        : '',
  );
  late final model = TextEditingController(
    text: widget.initial?.model ?? widget.kind.initialModel,
  );
  late final voice = TextEditingController(
    text: widget.initial?.voice ?? 'alloy',
  );
  late List<MCPToolSpec> catalog = widget.initial?.tools ?? const [];
  late final Set<String> selected = catalog.map((t) => t.name).toSet();
  bool get isMcp => widget.kind == ServiceKind.mcp;
  bool busy = false;
  bool obscure = true;
  String? error;
  final cancel = CancelToken();
  final _preview = CommunityVoice();
  bool _recording = false;
  Future<void> _testVoice() async {
    if (busy) return;
    final media = CommunityMedia();
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final service = profile;
      service.endpoint;
      if (widget.kind == ServiceKind.speech) {
        final audio = await media.speech(service, '你好，这是语音合成测试。', cancel);
        if (mounted) {
          await _preview.play(audio);
        }
      } else if (!_recording) {
        _recording = await _preview.start();
        if (!_recording) {
          throw const MediaFailure('无法录音，请检查麦克风权限');
        }
      } else {
        _recording = false;
        final result = await _preview.finish(
          (file) => media.transcribe(service, file, cancel),
        );
        if (mounted && result != null) {
          await showDialog<void>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('转写结果'),
              content: SingleChildScrollView(child: Text(result)),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('完成'),
                ),
              ],
            ),
          );
        }
      }
    } catch (e) {
      error = e is MediaFailure
          ? e.message
          : e is ModelEndpointException
          ? e.message
          : '测试未完成，请检查配置';
    } finally {
      media.close();
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    cancel.cancel();
    _preview.dispose();
    for (final value in [address, token, model, voice, headers]) {
      value.dispose();
    }
    super.dispose();
  }

  ServiceProfile get profile => ServiceProfile(
    kind: widget.kind,
    address: address.text.trim(),
    key: token.text.trim(),
    extraHeaders: isMcp ? ServiceProfile.parseHeaders(headers.text) : const {},
    model: model.text.trim(),
    voice: voice.text.trim(),
    tools: catalog.where((item) => selected.contains(item.name)).toList(),
  );

  void _changed({bool host = false}) {
    setState(() {
      if (host) {
        token.clear();
        headers.clear();
      }
      selected.clear();
      catalog = const [];
      error = null;
    });
  }

  Future<void> _scan() async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final source = ServiceProfile(
        kind: widget.kind,
        address: address.text.trim(),
        key: token.text.trim(),
        model: 'scan',
        voice: 'scan',
      );
      final media = CommunityMedia();
      late final List<String> rows;
      try {
        rows = await media.models(source, cancel);
      } finally {
        media.close();
      }
      if (!mounted) return;
      if (rows.isEmpty) throw const MediaFailure('模型列表为空，请手动输入');
      var query = '';
      final result = await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, update) {
            final items = rows
                .where((m) => m.toLowerCase().contains(query))
                .toList();
            return Padding(
              padding: EdgeInsets.only(
                bottom: MediaQuery.viewInsetsOf(ctx).bottom,
              ),
              child: Column(
                children: [
                  const ListTile(
                    title: Text('选择模型'),
                    subtitle: Text('服务返回的全部模型，请选择支持该功能的模型。'),
                  ),
                  TextField(
                    decoration: const InputDecoration(
                      prefixIcon: Icon(Icons.search),
                      hintText: '搜索模型',
                    ),
                    onChanged: (v) =>
                        update(() => query = v.trim().toLowerCase()),
                  ),
                  Expanded(
                    child: ListView.builder(
                      itemCount: items.length,
                      itemBuilder: (_, i) => ListTile(
                        title: Text(items[i]),
                        onTap: () => Navigator.pop(ctx, items[i]),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      );
      if (mounted && result != null) model.text = result;
    } catch (e) {
      error = e is ModelEndpointException ? e.message : '无法读取模型，可手动填写模型名称';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _run({bool discover = false, bool remove = false}) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (discover) {
        final next = await CommunityMcp(profile).discover(cancel);
        if (!mounted) return;
        selected.removeWhere((name) => !next.any((t) => t.name == name));
        catalog = next;
        if (next.isEmpty) error = '未发现可用工具，请检查服务地址和权限';
      } else {
        if (remove) {
          final yes = await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              title: Text('移除${widget.kind.label}配置？'),
              content: const Text('会清除该服务的本地密钥和授权，保留历史消息。'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: const Text('移除'),
                ),
              ],
            ),
          );
          if (yes != true || !mounted) return;
          if (isMcp) {
            await widget.store.removeMcp(widget.initial!.address);
          } else {
            await widget.store.remove(widget.kind);
          }
        } else {
          if (isMcp &&
              widget.initial == null &&
              (await widget.store.mcpProfiles()).any(
                (p) => p.address == profile.address,
              )) {
            throw const ModelEndpointException('该服务已添加，请从列表中编辑');
          }
          await widget.store.save(profile, replacing: widget.initial?.address);
        }
        if (mounted) Navigator.pop(context, true);
      }
    } on ModelEndpointException catch (e) {
      error = e.message;
    } catch (_) {
      error = discover ? '无法读取工具，请检查 MCP 地址、令牌及服务状态' : '保存失败，请检查配置与系统安全存储';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AsOneAppBar(
      title: widget.kind.label,
      actions: [
        TextButton(
          onPressed: busy || _recording ? null : () => _run(),
          child: const Text('保存'),
        ),
      ],
    ),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        AsOneSurface(
          child: Column(
            children: [
              TextField(
                controller: address,
                enabled: !busy && !_recording,
                autocorrect: false,
                keyboardType: TextInputType.url,
                onChanged: (_) => _changed(host: true),
                decoration: InputDecoration(
                  labelText: isMcp ? 'MCP 服务地址' : 'API 地址',
                  hintText: isMcp
                      ? 'https://example.com/mcp'
                      : 'https://example.com/v1',
                ),
              ),
              TextField(
                controller: token,
                enabled: !busy && !_recording,
                obscureText: obscure,
                enableSuggestions: false,
                autocorrect: false,
                onChanged: (_) => _changed(),
                decoration: InputDecoration(
                  labelText: isMcp ? 'Bearer 令牌（可选）' : 'API Key',
                  suffixIcon: IconButton(
                    onPressed: () => setState(() => obscure = !obscure),
                    tooltip: obscure ? '显示密钥' : '隐藏密钥',
                    icon: Icon(
                      obscure
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                    ),
                  ),
                ),
              ),
              if (isMcp)
                TextField(
                  controller: headers,
                  enabled: !busy && !_recording,
                  obscureText: obscure,
                  enableSuggestions: false,
                  autocorrect: false,
                  onChanged: (_) => _changed(),
                  decoration: const InputDecoration(
                    labelText: '自定义请求头（JSON，可选）',
                    hintText: '{"X-API-Key":"…"}',
                  ),
                ),
              if (!isMcp)
                TextField(
                  controller: model,
                  enabled: !busy && !_recording,
                  decoration: InputDecoration(
                    labelText: '模型名称',
                    suffixIcon: TextButton(
                      onPressed: busy || _recording ? null : _scan,
                      child: const Text('扫描模型'),
                    ),
                  ),
                ),
              if (widget.kind == ServiceKind.speech)
                TextField(
                  controller: voice,
                  enabled: !busy && !_recording,
                  decoration: const InputDecoration(labelText: '音色 ID'),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Text(switch (widget.kind) {
          ServiceKind.speech => '朗读会把选中的回复文字发送到此服务，返回 MP3 音频。',
          ServiceKind.transcript =>
            '录音只在松开或选择转文字时交给此服务。松开发送识别文字，滑到「转文字」可编辑。取消时丢弃录音。',
          ServiceKind.image => '确认后会发送画面描述、尺寸及所选参考图。生成结果作为对话附件保存在本机。',
          ServiceKind.mcp =>
            '支持 Streamable HTTP。已勾选的工具定义会提供给聊天模型。每次执行前都会展示服务地址和参数，结果将返回给模型。仅连接可信服务。',
        }, style: AsOneTheme.secondaryStyle),
        if (error != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(
              error!,
              style: const TextStyle(color: AsOneTheme.danger),
            ),
          ),
        if (busy) const LinearProgressIndicator(),
        if (widget.kind == ServiceKind.speech ||
            widget.kind == ServiceKind.transcript)
          OutlinedButton(
            onPressed: busy ? null : _testVoice,
            child: Text(
              widget.kind == ServiceKind.speech
                  ? '试听语音'
                  : _recording
                  ? '结束录音并发送到此接口转写'
                  : '测试联网转写',
            ),
          ),
        if (_recording)
          TextButton(
            onPressed: busy
                ? null
                : () async {
                    await _preview.cancel();
                    if (mounted) setState(() => _recording = false);
                  },
            child: const Text('取消录音'),
          ),
        if (isMcp) ...[
          OutlinedButton(
            onPressed: busy ? null : () => _run(discover: true),
            child: const Text('连接并读取工具'),
          ),
          for (final tool in catalog)
            CheckboxListTile(
              value: selected.contains(tool.name),
              title: Text(tool.name),
              subtitle: Text(
                tool.description,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
              onChanged: busy
                  ? null
                  : (on) => setState(() {
                      if (on == true) {
                        selected.add(tool.name);
                      } else {
                        selected.remove(tool.name);
                      }
                    }),
            ),
        ],
        if (widget.initial != null)
          TextButton(
            onPressed: busy || _recording ? null : () => _run(remove: true),
            child: const Text(
              '移除配置',
              style: TextStyle(color: AsOneTheme.danger),
            ),
          ),
      ],
    ),
  );
}
