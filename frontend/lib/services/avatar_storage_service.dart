import 'dart:io';

import 'package:path_provider/path_provider.dart';

class AvatarStorageService {
  const AvatarStorageService._();

  static Future<String> importImage(
    String sourcePath, {
    required String category,
  }) async {
    final source = File(sourcePath);
    if (!await source.exists()) {
      throw StateError('所选图片已不可用，请重新选择');
    }

    final support = await getApplicationSupportDirectory();
    final directory = Directory(
      '${support.path}${Platform.pathSeparator}avatars'
      '${Platform.pathSeparator}$category',
    );
    await directory.create(recursive: true);

    final extension = _safeExtension(sourcePath);
    final target = File(
      '${directory.path}${Platform.pathSeparator}'
      '${DateTime.now().microsecondsSinceEpoch}.$extension',
    );
    return (await source.copy(target.path)).path;
  }

  static Future<void> removeAssistantAvatar(String path) async {
    if (path.isEmpty) return;
    try {
      final support = await getApplicationSupportDirectory();
      final file = File(path);
      final directory = Directory('${support.path}/avatars/assistants');
      if (file.parent.absolute.path != directory.absolute.path ||
          !RegExp(r'^\d+\.png$').hasMatch(file.uri.pathSegments.last)) {
        return;
      }
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.file) {
        await file.delete();
      }
    } on Object {
      // 清理缓存失败时保留已保存的助手资料。
    }
  }

  static String _safeExtension(String path) {
    final name = path.split(RegExp(r'[/\\]')).last;
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot == name.length - 1) return 'img';
    final extension = name.substring(dot + 1).toLowerCase();
    return RegExp(r'^[a-z0-9]{1,8}$').hasMatch(extension) ? extension : 'img';
  }
}
