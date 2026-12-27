import 'dart:io';
import 'dart:isolate';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

class CommunityRecognition {
  static const url =
      'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17.tar.bz2';
  static const size = 163002883;
  static const digest =
      '7d1efa2138a65b0b488df37f8b89e3d91a60676e416f515b952358d83dfd347e';
  static bool _busy = false;
  static Future<Directory> _folder() async => Directory(
    '${(await getApplicationSupportDirectory()).path}/community-sensevoice-20240717',
  );

  static Future<bool> ready() async {
    final root = await _folder();
    return await File('${root.path}/model.int8.onnx').exists() &&
        await File('${root.path}/tokens.txt').exists();
  }

  static Future<void> install(
    CancelToken cancel,
    void Function(double?) progress, {
    String? source,
  }) async {
    if (_busy) throw StateError('正在处理语音资源');
    _busy = true;
    final http = Dio();
    Directory? work;
    try {
      if (await ready()) return;
      final target = await _folder();
      work = await target.parent.createTemp('sensevoice-install-');
      final file = File('${work.path}/model.tar.bz2');
      if (source != null) {
        if (await File(source).length() != size) {
          throw const FormatException('资源包大小不符');
        }
        await File(source).copy(file.path);
      } else {
        await http.download(
          url,
          file.path,
          cancelToken: cancel,
          options: Options(receiveTimeout: const Duration(seconds: 60)),
          onReceiveProgress: (n, total) {
            if (n > size) {
              cancel.cancel();
              return;
            }
            progress(n / size);
          },
        );
      }
      progress(null);
      if (cancel.isCancelled) return;
      await extract(file, work);
      if (cancel.isCancelled) return;
      await target.create(recursive: true);
      for (final name in ['model.int8.onnx', 'tokens.txt']) {
        await File('${work.path}/$name').rename('${target.path}/$name');
      }
    } finally {
      http.close(force: true);
      _busy = false;
      if (work != null && await work.exists()) {
        await work.delete(recursive: true);
      }
    }
  }

  // 只解包校验通过的指定模型，离开页面后不启动新下载。
  static Future<void> extract(File file, Directory work) async {
    if (await file.length() != size ||
        (await sha256.bind(file.openRead()).single).toString() != digest) {
      throw const FormatException('本地语音资源校验失败');
    }
    final path = file.path;
    final folder = work.path;
    await Isolate.run(() => extractFileToDisk(path, folder));
    final entries = await work
        .list(recursive: true, followLinks: false)
        .where((entity) => entity is File)
        .toList();
    for (final name in ['model.int8.onnx', 'tokens.txt']) {
      final item = entries.singleWhere((e) => e.uri.pathSegments.last == name);
      await item.rename('$folder/$name');
    }
  }

  static Future<String> recognize(File recording, CancelToken cancel) async {
    if (_busy) throw StateError('本地语音识别忙');
    _busy = true;
    try {
      if (!await ready()) throw StateError('请先安装本地识别资源');
      final path = recording.path;
      final folder = (await _folder()).path;
      if (cancel.isCancelled) throw cancel.cancelError!;
      final result = await Isolate.run(() => decode(folder, path));
      if (cancel.isCancelled) throw cancel.cancelError!;
      return result;
    } finally {
      _busy = false;
    }
  }

  static String decode(String root, String path) {
    sherpa.initBindings();
    final wave = sherpa.readWave(path);
    if (wave.samples.isEmpty ||
        wave.sampleRate < 8000 ||
        wave.samples.length > 120 * wave.sampleRate) {
      throw const FormatException('录音文件不可用');
    }
    final recognizer = sherpa.OfflineRecognizer(
      sherpa.OfflineRecognizerConfig(
        model: sherpa.OfflineModelConfig(
          senseVoice: sherpa.OfflineSenseVoiceModelConfig(
            model: '$root/model.int8.onnx',
            language: 'auto',
            useInverseTextNormalization: true,
          ),
          tokens: '$root/tokens.txt',
          numThreads: 2,
          modelType: 'sense_voice',
          debug: false,
        ),
      ),
    );
    try {
      final stream = recognizer.createStream();
      try {
        stream.acceptWaveform(
          samples: wave.samples,
          sampleRate: wave.sampleRate,
        );
        recognizer.decode(stream);
        return recognizer
            .getResult(stream)
            .text
            .replaceAll(RegExp(r'<\|[^|]+\|>'), '')
            .trim();
      } finally {
        stream.free();
      }
    } finally {
      recognizer.free();
    }
  }
}
