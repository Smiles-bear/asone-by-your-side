import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'local_core/core_database.dart';
import 'local_core/message_contract_facade.dart';
import 'package:dio/dio.dart';
import 'package:path_provider/path_provider.dart';

import 'community_services.dart';
import 'community_recognition.dart';

class MediaFailure implements Exception {
  const MediaFailure(this.message);
  final String message;
}

class CommunityMedia {
  CommunityMedia({Dio? dio})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 20),
              sendTimeout: const Duration(seconds: 60),
              receiveTimeout: const Duration(minutes: 3),
            ),
          );
  final Dio _dio;
  void close() => _dio.close(force: true);

  Future<Uint8List> _request(
    Uri endpoint,
    CancelToken cancel, {
    Object? data,
    Map<String, String>? headers,
    required int limit,
  }) async {
    try {
      final response = await _dio.requestUri<ResponseBody>(
        endpoint,
        data: data,
        cancelToken: cancel,
        options: Options(
          method: data == null ? 'GET' : 'POST',
          headers: headers,
          followRedirects: false,
          responseType: ResponseType.stream,
          receiveDataWhenStatusError: false,
        ),
      );
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.data!.stream) {
        if (bytes.length + chunk.length > limit) {
          throw const MediaFailure('返回内容过大');
        }
        bytes.add(chunk);
      }
      if (bytes.isEmpty || cancel.isCancelled) {
        throw const MediaFailure('未收到有效内容');
      }
      return bytes.takeBytes();
    } on DioException catch (e) {
      throw MediaFailure(switch (e.response?.statusCode) {
        401 || 403 => '认证失败，请检查该服务的密钥和权限',
        404 => '接口不存在，请检查服务地址和模型',
        429 => '请求受限，请检查额度或稍后重试',
        _ => '请求未完成，请检查服务配置和网络',
      });
    }
  }

  Future<String> transcribe(
    ServiceProfile profile,
    File file,
    CancelToken cancel,
  ) async {
    if (profile.kind != ServiceKind.transcript) throw ArgumentError('转写配置无效');
    final length = await file.length();
    if (length < 3200 || length > 5 * 1024 * 1024) {
      throw const MediaFailure('请录制 0.1 到 120 秒的语音');
    }
    if (profile == ServiceProfile.local) {
      try {
        final text = await CommunityRecognition.recognize(file, cancel);
        if (text.isNotEmpty) return text;
      } catch (_) {
        throw const MediaFailure('本地识别失败，请检查资源或重试。录音未上传。');
      }
      throw const MediaFailure('未识别到文字，请重试');
    }
    final body = FormData.fromMap({
      'model': profile.model,
      'file': await MultipartFile.fromFile(
        file.path,
        filename: 'voice.wav',
        contentType: DioMediaType('audio', 'wav'),
      ),
    });
    final bytes = await _request(
      profile.endpoint,
      cancel,
      data: body,
      headers: profile.headers,
      limit: 256 * 1024,
    );
    final result = jsonDecode(utf8.decode(bytes));
    final text = result is Map ? result['text'] : null;
    if (text is! String || text.trim().isEmpty) {
      throw const MediaFailure('没有识别到文字，请重试');
    }
    return text.trim();
  }

  Future<Uint8List> speech(
    ServiceProfile profile,
    String text,
    CancelToken cancel,
  ) async {
    if (profile.kind != ServiceKind.speech) throw ArgumentError('语音配置无效');
    if (text.trim().isEmpty || text.length > 4096) {
      throw const MediaFailure('请选择 1 到 4096 字的消息');
    }
    final bytes = await _request(
      profile.endpoint,
      cancel,
      headers: profile.headers,
      limit: 16 * 1024 * 1024,
      data: {
        'model': profile.model,
        'input': text,
        'voice': profile.voice,
        'response_format': 'mp3',
      },
    );
    if (bytes.length < 4 ||
        !(bytes[0] == 0xff && bytes[1] & 0xe0 == 0xe0 ||
            ascii.decode(bytes.take(3).toList(), allowInvalid: true) ==
                'ID3')) {
      throw const MediaFailure('没有收到可播放的 MP3 音频');
    }
    return bytes;
  }

  Future<List<String>> models(
    ServiceProfile profile,
    CancelToken cancel,
  ) async {
    if (profile.kind == ServiceKind.mcp) throw const MediaFailure('请使用模型服务');
    final url = profile.endpoint;
    final target = url.replace(
      path:
          '${url.path.substring(0, url.path.length - profile.kind.path.length)}models',
    );
    final bytes = await _request(
      target,
      cancel,
      headers: profile.headers,
      limit: 2048 * 1024,
    );
    final body = jsonDecode(utf8.decode(bytes));
    final rows = body is Map ? body['data'] : null;
    if (rows is! List) throw const MediaFailure('模型列表为空，可手动输入名称');
    return rows
        .whereType<Map>()
        .map((r) => r['id'])
        .whereType<String>()
        .where((v) => v.trim().isNotEmpty && v.length <= 256)
        .toSet()
        .toList()
      ..sort();
  }

  Future<Uint8List> generate(
    ServiceProfile profile,
    String prompt,
    String size,
    CancelToken cancel, {
    required Future<bool> Function(String host) approveDownload,
    File? reference,
  }) async {
    if (profile.kind != ServiceKind.image ||
        prompt.trim().isEmpty ||
        prompt.length > 4000) {
      throw const MediaFailure('请填写 1 到 4000 字的画面描述');
    }
    final url = profile.endpoint;
    final data = <String, dynamic>{
      'model': profile.model,
      'prompt': prompt,
      'n': 1,
      if (size.isNotEmpty) 'size': size,
    };
    if (reference != null) {
      if (await reference.length() > 12 * 1024 * 1024) {
        throw const MediaFailure('参考图不能超过 12 MB');
      }
      final bytes = await reference.readAsBytes();
      final ext = await _imageExtension(bytes);
      data['image'] = MultipartFile.fromBytes(
        bytes,
        filename: 'reference.$ext',
        contentType: DioMediaType('image', ext == 'jpg' ? 'jpeg' : ext),
      );
    }
    final result = await _request(
      reference == null
          ? url
          : url.replace(
              path: url.path.replaceFirst(
                RegExp(r'/images/generations$'),
                '/images/edits',
              ),
            ),
      cancel,
      headers: profile.headers,
      limit: 24 * 1024 * 1024,
      data: reference == null ? data : FormData.fromMap(data),
    );
    final decoded = jsonDecode(utf8.decode(result));
    final list = decoded is Map ? decoded['data'] : null;
    final item = list is List && list.isNotEmpty ? list.first : null;
    if (item is! Map) throw const MediaFailure('未收到生成的图片，请检查生图模型');
    final encoded = item['b64_json'];
    if (encoded is String && encoded.isNotEmpty) return base64Decode(encoded);
    final uri = Uri.tryParse(
      item['url'] is String ? item['url'] as String : '',
    );
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        cancel.isCancelled ||
        !await approveDownload(uri.authority) ||
        cancel.isCancelled) {
      throw const MediaFailure('未下载图片');
    }
    // 下载服务商返回的图片时不附带 API 凭据，也不自动跟随重定向。
    return _request(uri, cancel, limit: 16 * 1024 * 1024);
  }
}

Future<String> _imageExtension(Uint8List bytes) async {
  if (bytes.length < 12 || bytes.length > 18 * 1024 * 1024) {
    throw const MediaFailure('图片大小无效');
  }
  final String extension;
  if (bytes[0] == 137 && bytes[1] == 80 && bytes[2] == 78 && bytes[3] == 71) {
    extension = 'png';
  } else if (bytes[0] == 255 && bytes[1] == 216 && bytes[2] == 255) {
    extension = 'jpeg';
  } else if (String.fromCharCodes(bytes, 0, 4) == 'RIFF' &&
      String.fromCharCodes(bytes, 8, 12) == 'WEBP') {
    extension = 'webp';
  } else {
    throw const MediaFailure('请使用返回 PNG、JPEG 或 WebP 的生图服务');
  }
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    final info = await ui.ImageDescriptor.encoded(buffer);
    try {
      if (info.width * info.height > 16777216) {
        throw const MediaFailure('图片分辨率过高');
      }
      final codec = await info.instantiateCodec(targetWidth: 64);
      try {
        (await codec.getNextFrame()).image.dispose();
      } finally {
        codec.dispose();
      }
    } finally {
      info.dispose();
    }
  } finally {
    buffer.dispose();
  }
  return extension;
}

Future<void> saveGeneratedImage(
  MessageContractFacade messages,
  String conversationId,
  String prompt,
  Uint8List bytes,
  CancelToken cancel, {
  Directory? temporaryRoot,
}) async {
  if (cancel.isCancelled) return;
  final extension = await _imageExtension(bytes);
  if (cancel.isCancelled) return;
  final temp = await (temporaryRoot ?? await getTemporaryDirectory())
      .createTemp('community-image-');
  try {
    final file = await File(
      '${temp.path}/image.$extension',
    ).writeAsBytes(bytes);
    if (cancel.isCancelled) return;
    // 提示词由用户输入，后续聊天与记忆整理都应保留它的真实来源。
    final message = await messages.saveMessage(
      conversationId,
      'user',
      '[对话生图] $prompt',
    );
    try {
      await messages.attachLocalFileToMessage(
        messageId: message.id,
        sourcePath: file.path,
        originalName: '对话生图.$extension',
        mimeType: 'image/$extension',
      );
    } catch (_) {
      await messages.deleteMessage(message.id);
      rethrow;
    }
    if (cancel.isCancelled) await messages.deleteMessage(message.id);
  } finally {
    await temp.delete(recursive: true);
  }
}

Future<File?> readGeneratedImage(
  CoreDatabase database,
  String messageId,
  String attachmentId,
) async {
  final db = await database.open();
  final rows = await db.rawQuery(
    '''
    SELECT a.storage_path FROM attachments a
    JOIN message_attachments ma ON ma.attachment_id = a.id
    JOIN messages m ON m.id = ma.message_id
    WHERE m.id = ? AND a.id = ? AND m.is_deleted = 0 AND ma.status = 'available'
  ''',
    [messageId, attachmentId],
  );
  final path = rows.firstOrNull?['storage_path'];
  if (path is! String ||
      !RegExp(
        r'^attachments/[0-9a-f]{2}/[0-9a-f]{64}\.(png|jpg|jpeg|webp)$',
      ).hasMatch(path)) {
    return null;
  }
  return File('${(await database.filesDirectory).path}/$path');
}
