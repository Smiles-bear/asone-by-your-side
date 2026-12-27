import 'dart:io';
import 'dart:math' as math;
import 'theme/asone_theme.dart';
import 'widgets/asone_icons.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'public_core.dart';

// 正式版聊天快捷操作网格与待发送附件栏。仅保留公开的附件类型。
enum ChatShortcut {
  image('图片', AsOneIconName.image),
  camera('相机', AsOneIconName.camera),
  file('文件', AsOneIconName.folder),
  link('链接', AsOneIconName.link),
  settings('群聊设置', AsOneIconName.sliders),
  pasteText('粘贴文字', AsOneIconName.copy),
  imageGeneration('生图', AsOneIconName.image),
  conversationSettings('对话设置', AsOneIconName.sliders),
  memory('记忆', AsOneIconName.data),
  tools('工具', AsOneIconName.settings),
  systemPrompt('系统设定', AsOneIconName.settings),
  userProfile('用户资料', AsOneIconName.user),
  world('世界', AsOneIconName.folder);

  const ChatShortcut(this.label, this.icon);
  final String label;
  final AsOneIconName icon;
}

/// Room actions use the same four-column surface as single-chat shortcuts.
class ChatShortcuts extends StatelessWidget {
  const ChatShortcuts({super.key, required this.onAction, this.group = false});
  final bool group;

  final ValueChanged<ChatShortcut> onAction;

  @override
  Widget build(BuildContext context) {
    final actions = ChatShortcut.values
        .where(
          (entry) => group
              ? entry.index <= ChatShortcut.settings.index
              : entry != ChatShortcut.settings,
        )
        .toList();
    return Material(
      color: AsOneTheme.mainPageBg,
      child: SafeArea(
        top: false,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final labelHeight = MediaQuery.textScalerOf(context).scale(13);
            final cellWidth = (constraints.maxWidth - 42) / 4;
            final characters = math.max(1, (cellWidth / labelHeight).floor());
            final maxLines = math.max(1, (4 / characters).ceil());
            final tileHeight = 62 + labelHeight * 1.25 * maxLines;
            return SizedBox(
              height: math.min(
                tileHeight * (actions.length / 4).ceil() + 28,
                MediaQuery.sizeOf(context).height * .52,
              ),
              child: GridView.builder(
                primary: false,
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 4,
                  crossAxisSpacing: 6,
                  mainAxisSpacing: 6,
                  mainAxisExtent: tileHeight,
                ),
                itemCount: actions.length,
                itemBuilder: (context, index) =>
                    _tile(context, actions[index], maxLines),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _tile(BuildContext context, ChatShortcut action, int maxLines) {
    const foreground = Color(0xFF282422);
    return Semantics(
      button: true,
      child: InkWell(
        key: ValueKey(
          '${group ? "group" : "single"}-chat-quick-${action.name}',
        ),
        borderRadius: BorderRadius.circular(12),
        onTap: () => onAction(action),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Ink(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: Colors.white,
                  border: Border.all(color: const Color(0xFFE8E3DE)),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Center(
                  child: AsOneIcon(action.icon, size: 24, color: foreground),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                action.label,
                maxLines: maxLines,
                textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: foreground,
                  fontSize: 13,
                  height: 1.25,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class PendingChatAttachment {
  const PendingChatAttachment({
    required this.kind,
    required this.name,
    this.path,
    this.url,
    this.mimeType,
  });

  final String kind;
  final String name;
  final String? path;
  final String? url;
  final String? mimeType;
}

class PendingChatAttachments extends StatelessWidget {
  const PendingChatAttachments({
    super.key,
    required this.attachments,
    required this.onRemove,
  });

  final List<PendingChatAttachment> attachments;
  final ValueChanged<PendingChatAttachment> onRemove;

  @override
  Widget build(BuildContext context) {
    final previewPixels = (52 * MediaQuery.devicePixelRatioOf(context)).ceil();
    return Container(
      width: double.infinity,
      color: Theme.of(context).scaffoldBackgroundColor,
      padding: const EdgeInsets.fromLTRB(10, 7, 10, 4),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final attachment in attachments)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Container(
                      constraints: BoxConstraints(
                        maxWidth: attachment.kind == 'image' ? 54 : 170,
                      ),
                      height: 54,
                      padding: EdgeInsets.symmetric(
                        horizontal: attachment.kind == 'image' ? 0 : 9,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFFF8F6),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: const Color(0xFFE8DAD7)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (attachment.kind == 'image' &&
                              attachment.path != null)
                            ClipRRect(
                              borderRadius: BorderRadius.circular(8),
                              child: Image(
                                image: ResizeImage(
                                  FileImage(File(attachment.path!)),
                                  width: previewPixels,
                                  height: previewPixels,
                                  policy: ResizeImagePolicy.fit,
                                ),
                                width: 52,
                                height: 52,
                                fit: BoxFit.cover,
                              ),
                            )
                          else
                            AsOneIcon(
                              attachment.kind == 'link'
                                  ? AsOneIconName.link
                                  : AsOneIconName.document,
                              size: 22,
                              color: const Color(0xFF765E53),
                            ),
                          if (attachment.kind != 'image') ...[
                            const SizedBox(width: 7),
                            Flexible(
                              child: Text(
                                attachment.name,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: Color(0xFF3E322D),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    Positioned(
                      right: -5,
                      top: -5,
                      child: InkResponse(
                        onTap: () => onRemove(attachment),
                        radius: 14,
                        child: const CircleAvatar(
                          radius: 9,
                          backgroundColor: Color(0xFF4D4948),
                          child: AsOneIcon(
                            AsOneIconName.close,
                            size: 12,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

Future<List<PendingChatAttachment>> pickChatAttachments(
  BuildContext context,
  ChatShortcut action,
) async {
  if (action == ChatShortcut.link) {
    var value = '';
    final url = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('添加链接'),
        content: TextField(
          autofocus: true,
          keyboardType: TextInputType.url,
          onChanged: (text) => value = text.trim(),
          decoration: const InputDecoration(hintText: 'https://'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, value),
            child: const Text('添加'),
          ),
        ],
      ),
    );
    if (url == null) return [];
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        url.length > 4096) {
      throw const FormatException('请输入有效的网页链接');
    }
    return [PendingChatAttachment(kind: 'link', name: uri.host, url: url)];
  }
  if (action == ChatShortcut.camera) {
    final path = await const MethodChannel(
      'community/system_photo',
    ).invokeMethod<String>('takePhoto');
    if (path == null) return [];
    return [
      PendingChatAttachment(
        kind: 'image',
        name: '拍照.jpg',
        path: path,
        mimeType: 'image/jpeg',
      ),
    ];
  }
  const images = {
    'jpg': 'image/jpeg',
    'jpeg': 'image/jpeg',
    'png': 'image/png',
    'webp': 'image/webp',
  };
  const docs = {
    'txt': 'text/plain',
    'md': 'text/markdown',
    'json': 'application/json',
    'csv': 'text/csv',
    'pdf': 'application/pdf',
  };
  final image = action == ChatShortcut.image;
  final result = await FilePicker.pickFiles(
    type: image ? FileType.image : FileType.custom,
    allowedExtensions: image ? null : docs.keys.toList(),
    allowMultiple: true,
    withData: false,
  );
  if (result == null) return [];
  final pending = <PendingChatAttachment>[];
  for (final f in result.files) {
    final mime = (image ? images : docs)[f.extension?.toLowerCase()];
    if (mime == null || f.path == null) {
      throw const FormatException(
        '请使用 JPG、PNG、WebP 图片或 PDF、TXT、MD、CSV、JSON 文档',
      );
    }
    pending.add(
      PendingChatAttachment(
        kind: image ? 'image' : 'file',
        name: f.name,
        path: f.path,
        mimeType: mime,
      ),
    );
  }
  return pending;
}

Future<void> checkPendingFiles(List<PendingChatAttachment> items) async {
  if (items.length > 9) throw const FormatException('一次最多添加 9 个附件');
  int bytes = 0;
  for (final item in items) {
    if (item.path == null) continue;
    final size = await File(item.path!).length();
    if (size == 0 || size > 12 * 1024 * 1024) {
      throw const FormatException('文件为空或超过 12 MB');
    }
    bytes += size;
  }
  if (bytes > 20 * 1024 * 1024) throw const FormatException('附件合计不能超过 20 MB');
}

Future<String> persistUserAttachments(
  PublicCore core,
  String conversation,
  String content,
  List<PendingChatAttachment> items,
) async {
  await checkPendingFiles(items);
  final message = await core.messages.saveMessage(
    conversation,
    'user',
    content,
  );
  try {
    for (final item in items) {
      if (item.url != null) {
        await core.messages.attachLinkToMessage(
          messageId: message.id,
          url: item.url!,
        );
      } else {
        await core.messages.attachLocalFileToMessage(
          messageId: message.id,
          sourcePath: item.path!,
          originalName: item.name,
          mimeType: item.mimeType,
        );
      }
    }
    return message.id;
  } catch (_) {
    await core.messages.deleteMessage(message.id);
    rethrow;
  }
}
