import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import 'community_media.dart';

/// 一次录音使用独立的临时目录。退出、取消和转写完成均销毁临时文件。
class CommunityVoice {
  AudioRecorder? _recorder;
  AudioPlayer? _player;
  Directory? _recording;
  bool _disposed = false;
  int _generation = 0;
  Future<void> _pending = Future.value();

  Future<T> _serial<T>(Future<T> Function() operation) {
    final next = _pending.then((_) => operation());
    _pending = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<bool> start() {
    final revision = ++_generation;
    return _serial(() async {
      if (_disposed || revision != _generation || _recording != null) {
        return false;
      }
      final recorder = _recorder ??= AudioRecorder();
      if (!await recorder.hasPermission()) {
        throw const MediaFailure('请允许麦克风权限后再录音');
      }
      if (_disposed || revision != _generation) return false;
      _recording = await (await getTemporaryDirectory()).createTemp(
        'community-record-',
      );
      try {
        await recorder.start(
          const RecordConfig(
            encoder: AudioEncoder.wav,
            sampleRate: 16000,
            numChannels: 1,
            bitRate: 256000,
            autoGain: true,
            noiseSuppress: true,
            echoCancel: true,
          ),
          path: '${_recording!.path}/voice.wav',
        );
        return !_disposed && revision == _generation;
      } catch (_) {
        await _clearRecording();
        rethrow;
      }
    });
  }

  Stream<double> level() =>
      _recorder
          ?.onAmplitudeChanged(const Duration(milliseconds: 100))
          .map(
            (value) => ((value.current + 60) / 60).clamp(.05, 1.0).toDouble(),
          )
          .handleError((Object _) {}) ??
      const Stream.empty();

  Future<void> _clearRecording() async {
    final dir = _recording;
    _recording = null;
    if (dir != null && await dir.exists()) await dir.delete(recursive: true);
  }

  Future<String?> finish(Future<String> Function(File) transcribe) =>
      _serial(() async {
        if (_recording == null || _disposed) return null;
        final revision = _generation;
        try {
          final path = await _recorder!.stop();
          if (path == null || _disposed || revision != _generation) return null;
          final text = await transcribe(File(path));
          return !_disposed && revision == _generation ? text : null;
        } finally {
          await _clearRecording();
        }
      });

  Future<void> cancel() {
    _generation++;
    return _serial(() async {
      if (_recording == null) return;
      try {
        await _recorder?.cancel();
      } finally {
        await _clearRecording();
      }
    });
  }

  Future<void> play(Uint8List bytes, {bool recording = false}) async {
    if (_disposed) return;
    final next = ++_generation;
    await stop();
    if (_disposed || next != _generation) return;
    final dir = await (await getTemporaryDirectory()).createTemp(
      'community-speech-',
    );
    try {
      final file = await File(
        '${dir.path}/speech.${recording ? 'wav' : 'mp3'}',
      ).writeAsBytes(bytes);
      if (_disposed || next != _generation) return;
      final player = _player = AudioPlayer();
      try {
        await player.setFilePath(file.path);
        if (!_disposed && next == _generation && _player == player) {
          await player.play();
        }
      } finally {
        if (_player == player) _player = null;
        await player.dispose();
      }
    } finally {
      await dir.delete(recursive: true);
    }
  }

  Future<void> stop() async {
    final player = _player;
    _player = null;
    await player?.stop();
  }

  Future<void> dispose() async {
    _disposed = true;
    await stop();
    await cancel();
    await _recorder?.dispose();
  }
}
