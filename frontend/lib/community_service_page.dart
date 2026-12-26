import 'package:asone_contracts/asone_contracts.dart';
import 'services/model_endpoint.dart';
import 'theme/asone_theme.dart';
import 'widgets/asone_app_bar.dart';
import 'widgets/asone_feedback.dart';
import 'widgets/asone_surface.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';

import 'community_services.dart';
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
  bool basic = false;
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
      for (final kind in ServiceKind.values) {
        profiles[kind] = await store.read(kind);
      }
      failed = false;
    } catch (_) {
      failed = true;
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> _edit(ServiceKind kind) async {
    final done = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) =>
            _ServiceEditor(store: store, kind: kind, initial: profiles[kind]),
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
                      subtitle: const Text('读取本地时间，搜索当前单聊。搜索前需要你确认。'),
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
                    _tile(
                      ServiceKind.mcp,
                      Icons.extension_outlined,
                      '连接服务器并选择允许调用的工具',
                    ),
                  ],
                ),
              ),
              const Padding(
                padding: EdgeInsets.all(12),
                child: Text(
                  '设置只对当前助手的单聊生效。语音和生图支持 OpenAI 兼容接口，第三方服务可能收费。密钥保存在本机安全存储中。',
                  style: AsOneTheme.captionStyle,
                ),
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
  @override
  void dispose() {
    cancel.cancel();
    for (final value in [address, token, model, voice]) {
      value.dispose();
    }
    super.dispose();
  }

  ServiceProfile get profile => ServiceProfile(
    kind: widget.kind,
    address: address.text.trim(),
    key: token.text.trim(),
    model: model.text.trim(),
    voice: voice.text.trim(),
    tools: catalog.where((item) => selected.contains(item.name)).toList(),
  );

  void _changed({bool host = false}) {
    setState(() {
      if (host) token.clear();
      selected.clear();
      catalog = const [];
      error = null;
    });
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
          await widget.store.remove(widget.kind);
        } else {
          await widget.store.save(profile);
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
          onPressed: busy ? null : () => _run(),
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
                enabled: !busy,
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
                enabled: !busy,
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
              if (!isMcp)
                TextField(
                  controller: model,
                  enabled: !busy,
                  decoration: const InputDecoration(labelText: '模型名称'),
                ),
              if (widget.kind == ServiceKind.speech)
                TextField(
                  controller: voice,
                  enabled: !busy,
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
          ServiceKind.image => '生成时只发送你确认的画面描述和尺寸，生成结果作为对话附件保存在本机。',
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
            onPressed: busy ? null : () => _run(remove: true),
            child: const Text(
              '移除配置',
              style: TextStyle(color: AsOneTheme.danger),
            ),
          ),
      ],
    ),
  );
}
