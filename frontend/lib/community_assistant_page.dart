import 'package:asone_contracts/asone_contracts.dart';
import 'theme/asone_theme.dart';
import 'widgets/asone_app_bar.dart';
import 'widgets/asone_empty_state.dart';
import 'widgets/asone_feedback.dart';
import 'widgets/asone_icons.dart';
import 'widgets/asone_list_tile.dart';
import 'widgets/chat_page_route.dart';
import 'pages/model_service_list_page.dart';
import 'package:flutter/material.dart';

import 'community_chat_page.dart';
import 'community_assistant_form_page.dart';
import 'community_memory_page.dart';
import 'community_assistant_settings.dart';
import 'community_world_page.dart';
import 'community_service_page.dart';
import 'community_services.dart';

/// 社区版助手页：沿用正式版列表的视觉结构，只保留本地助手和 API 对话入口。
class CommunityAssistantListPage extends StatefulWidget {
  const CommunityAssistantListPage({super.key});

  @override
  State<CommunityAssistantListPage> createState() =>
      _CommunityAssistantListPageState();
}

class _CommunityAssistantListPageState
    extends State<CommunityAssistantListPage> {
  List<Assistant> _assistants = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadAssistants();
  }

  Future<void> _loadAssistants() async {
    try {
      final list = await OpenCoreBinding.instance.assistants.getAssistants();
      if (!mounted) return;
      setState(() {
        _assistants = list;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
      _toast('助手加载失败，请稍后重试');
    }
  }

  Future<void> _createAssistant() async {
    final services = await OpenCoreBinding.instance.modelServices
        .getModelServices();
    final usableServices = services
        .where(
          (service) =>
              service.baseUrl.trim().isNotEmpty &&
              !service.baseUrl.contains('example.invalid') &&
              service.model.trim().isNotEmpty,
        )
        .toList(growable: false);
    if (usableServices.isEmpty) {
      if (!mounted) return;
      _toast('请先在“我的 > 模型服务”添加可用配置');
      return;
    }

    if (!mounted) return;
    final result = await Navigator.of(context)
        .push<CommunityAssistantFormResult>(
          MaterialPageRoute(builder: (_) => const CommunityAssistantFormPage()),
        );
    if (!mounted || result == null) return;
    await _loadAssistants();
    if (result.assistant != null) _toast('助手已创建，可在对话页开始聊天');
  }

  Future<void> _openAssistant(Assistant assistant) async {
    if (assistant.modelServiceId.trim().isEmpty) {
      _toast('该助手还没有绑定模型服务');
      return;
    }
    try {
      final conversation = await OpenCoreBinding.instance.assistants
          .getOrCreatePrimaryConversation(assistant.id);
      if (!mounted) return;
      await Navigator.of(context).push<void>(
        ChatPageRoute(
          builder: (_) => CommunityChatPage(
            initialConversation: conversation,
            initialAssistant: assistant,
          ),
        ),
      );
    } catch (_) {
      if (mounted) _toast('暂时无法打开助手对话');
    }
  }

  Future<void> _manageAssistant(Assistant assistant) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              leading: const Icon(Icons.tune),
              title: const Text('系统设定'),
              onTap: () => Navigator.pop(context, 'settings'),
            ),
            ListTile(
              leading: const Icon(Icons.public),
              title: const Text('世界设定'),
              onTap: () => Navigator.pop(context, 'world'),
            ),
            ListTile(
              leading: const Icon(Icons.person_outline),
              title: const Text('用户资料'),
              onTap: () => Navigator.pop(context, 'profile'),
            ),
            ListTile(
              leading: const Icon(Icons.psychology_outlined),
              title: const Text('记忆'),
              onTap: () => Navigator.pop(context, 'memory'),
            ),
            ListTile(
              leading: const Icon(Icons.graphic_eq),
              title: const Text('语音、生图与工具'),
              onTap: () => Navigator.pop(context, 'services'),
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('编辑助手'),
              onTap: () => Navigator.pop(context, 'edit'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('删除助手'),
              onTap: () => Navigator.pop(context, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'services') {
      await openAssistantServices(context, assistant);
      return;
    }
    if (action == 'world') {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => CommunityWorldPage(assistant: assistant),
        ),
      );
      return;
    }
    if (action == 'settings' || action == 'profile') {
      await openCommunityAssistantSettings(
        context,
        assistant.id,
        userProfile: action == 'profile',
      );
      if (mounted) await _loadAssistants();
      return;
    }
    if (action == 'memory') {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => CommunityMemoryPage(assistant: assistant),
        ),
      );
      return;
    }
    if (action == 'edit') {
      final result = await Navigator.of(context)
          .push<CommunityAssistantFormResult>(
            MaterialPageRoute(
              builder: (_) => CommunityAssistantFormPage(assistant: assistant),
            ),
          );
      if (mounted && result != null) await _loadAssistants();
      return;
    }
    if (action == 'delete') {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('删除助手？'),
          content: Text('“${assistant.name}”及其主对话会从本机删除。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('删除'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      try {
        await OpenCoreBinding.instance.assistants.deleteAssistant(assistant.id);
        try {
          await CommunityServices(assistant.id).clear();
        } catch (_) {
          if (mounted) _toast('助手已删除，清理本机服务配置失败');
        }
        await _loadAssistants();
        _toast('助手已删除');
      } catch (_) {
        _toast('删除失败，请稍后重试');
      }
    }
  }

  void _openModelServices() {
    Navigator.of(context)
        .push<void>(
          MaterialPageRoute(builder: (_) => const ModelServiceListPage()),
        )
        .then((_) {
          if (mounted) _loadAssistants();
        });
  }

  void _toast(String message) {
    AsOneToast.show(context, message);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AsOneTheme.mainPageBg,
      appBar: AsOneAppBar(
        title: '助手',
        mainPage: true,
        actions: [
          AsOneIconButton(
            key: const Key('community-assistant-create'),
            tooltip: '新建助手',
            icon: AsOneIconName.add,
            onPressed: _createAssistant,
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _assistants.isEmpty
          ? Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const AsOneEmptyState(
                  icon: Icons.smart_toy_outlined,
                  title: '还没有助手',
                  description: '点右上角加号创建第一个助手',
                ),
                const SizedBox(height: 4),
                TextButton(
                  onPressed: _openModelServices,
                  child: const Text('先去配置模型服务'),
                ),
              ],
            )
          : RefreshIndicator(
              onRefresh: _loadAssistants,
              child: ListView.separated(
                itemCount: _assistants.length,
                separatorBuilder: (_, __) => const Divider(
                  height: 0.5,
                  indent: 78,
                  color: AsOneTheme.divider,
                ),
                itemBuilder: (context, index) {
                  final assistant = _assistants[index];
                  return AsOneListTile(
                    key: ValueKey('community-assistant-${assistant.id}'),
                    title: assistant.name,
                    subtitle: assistant.mainModel.isEmpty
                        ? '未配置模型'
                        : assistant.mainModel,
                    avatarPath: assistant.avatar,
                    fallbackIcon: Icons.smart_toy_outlined,
                    fallbackText: assistant.name.isEmpty
                        ? '助'
                        : assistant.name.characters.first,
                    onTap: () => _openAssistant(assistant),
                    onLongPress: () => _manageAssistant(assistant),
                  );
                },
              ),
            ),
    );
  }
}
