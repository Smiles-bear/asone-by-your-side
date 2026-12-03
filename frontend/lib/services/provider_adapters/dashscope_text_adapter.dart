import '../model_endpoint.dart';
import '../provider_registry.dart';
import 'adapter_types.dart';
import 'adapter_helpers.dart' show SseFrame;
import 'model_protocol_adapter.dart' show ProviderStreamTextChunk;
import 'dashscope_response.dart';
import 'openai_chat_adapter.dart';
import 'protocol_types.dart';

/// Native DashScope HTTP. Shared policies use logical message fields; only the
/// transport boundary produces input/parameters and the native SSE header.
class DashScopeTextAdapter extends OpenAIChatAdapter {
  @override
  String get protocolType => ProtocolType.dashscopeText;

  @override
  Map<String, String> streamHeaders(String baseUrl, String apiKey) => {
    ...headers(baseUrl, apiKey),
    'X-DashScope-SSE': 'enable',
  };

  @override
  List<String> candidateEndpoints(String baseUrl) =>
      requestEndpoints(baseUrl, 'qwen-plus');

  @override
  List<String> requestEndpoints(String baseUrl, String modelId) {
    final base = protocolModelBaseUrl(baseUrl, protocolType);
    if (base.endsWith('/services/aigc/text-generation/generation') ||
        base.endsWith('/services/aigc/multimodal-generation/generation')) {
      return [base];
    }
    final multimodal =
        _officialMultimodal(modelId, base) ?? _multimodal(modelId);
    return [
      modelEndpointUri(
        base,
        'services/aigc/${multimodal ? 'multimodal' : 'text'}-generation/generation',
      ).toString(),
    ];
  }

  bool? _officialMultimodal(String model, String? baseUrl) {
    final uri = baseUrl == null ? null : Uri.tryParse(baseUrl);
    if (uri == null ||
        uri.scheme != 'https' ||
        ProviderRegistry.instance.matchByHost(uri.host)?.id != 'qwen') {
      return null;
    }
    // An explicit native endpoint also selects its message format.
    final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
    if (path.endsWith('/multimodal-generation/generation')) return true;
    if (path.endsWith('/text-generation/generation')) return false;
    return switch (model.trim().toLowerCase()) {
      // Vision was added in the June 8 snapshot, after the stable May ID.
      'qwen3.7-max' ||
      'qwen3.7-max-preview' ||
      'qwen3.7-max-2026-05-17' ||
      'qwen3.7-max-2026-05-20' => false,
      'qwen4-max' ||
      'qwen4-max-preview' ||
      'deepseek-v4.1-flash' ||
      'deepseek-v4.1-flash-1017' ||
      'kimi-k2.5' ||
      'kimi-k2.6' ||
      'kimi-k2.7-code' ||
      'kimi-k3' ||
      'kimi-k3.1-pro' => true,
      _ => null,
    };
  }

  bool _multimodal(String model) {
    final id = model.toLowerCase();
    final version = RegExp(r'^qwen3\.(\d+)').firstMatch(id);
    return id.contains('-vl') ||
        id.contains('-omni') ||
        id.startsWith('qvq-') ||
        (version != null &&
            const {'5', '6', '7', '8'}.contains(version.group(1)));
  }

  @override
  Map<String, Object?> transportPayload(
    Map<String, Object?> payload, {
    String? baseUrl,
  }) {
    final model = payload['model'] as String;
    final messages = payload['messages'] as List;
    final official = _officialMultimodal(model, baseUrl);
    final multimodal =
        official ??
        (_multimodal(model) ||
            (baseUrl?.contains('/multimodal-generation/') ?? false));
    return {
      'model': model,
      'input': {
        'messages': [
          for (final raw in messages)
            _message(
              Map<String, Object?>.from(raw as Map),
              multimodal,
              officialText: official == false,
            ),
        ],
      },
      'parameters': {
        for (final entry in payload.entries)
          if (!const {
            'model',
            'messages',
            'stream',
            'stream_options',
            'max_completion_tokens',
            'reasoning_effort',
          }.contains(entry.key))
            entry.key: entry.value,
        if (payload['max_completion_tokens'] != null)
          'max_tokens': payload['max_completion_tokens'],
        'result_format': 'message',
        if (payload['stream'] == true) 'incremental_output': true,
      },
    };
  }

  Map<String, Object?> _message(
    Map<String, Object?> raw,
    bool multimodal, {
    required bool officialText,
  }) {
    final content = raw['content'];
    if (content is List) {
      final parts = [for (final part in content) _contentPart(part as Map)];
      if (officialText &&
          parts.every((part) => part.length == 1 && part['text'] is String)) {
        return {...raw, 'content': parts.map((part) => part['text']).join()};
      }
      return {...raw, 'content': parts};
    }
    if (multimodal && content is String) {
      return {
        ...raw,
        'content': [
          {'text': content},
        ],
      };
    }
    return raw;
  }

  Map<String, Object?> _contentPart(Map part) {
    if (part['type'] == 'text' && part['text'] is String) {
      return {'text': part['text']};
    }
    if (part['type'] == 'image_url' && part['image_url'] is Map) {
      return {'image': (part['image_url'] as Map)['url']};
    }
    // Already-native parts remain intact; never drop unknown media silently.
    return Map<String, Object?>.from(part);
  }

  @override
  Map<String, Object?> requireAnyToolPayload(Map<String, Object?> payload) {
    final tools = payload['tools'] as List;
    final function = (tools.first as Map)['function'] as Map;
    return {
      ...payload,
      'tool_choice': {
        'type': 'function',
        'function': {'name': function['name']},
      },
    };
  }

  @override
  String extractText(Map payload) =>
      super.extractText(dashscopeChatPayload(payload));

  @override
  String extractReasoning(Map payload) =>
      super.extractReasoning(dashscopeChatPayload(payload));

  @override
  Map<String, Object?>? extractNativeContinuation(Map payload) =>
      super.extractNativeContinuation(dashscopeChatPayload(payload));

  @override
  ProviderStreamTerminal streamTerminalFromFrame(SseFrame frame) =>
      super.streamTerminalFromFrame(_frame(frame));

  @override
  String streamTextFromFrame(SseFrame frame) =>
      super.streamTextFromFrame(_frame(frame));

  @override
  ProviderStreamTextChunk streamTextChunkFromFrame(SseFrame frame) =>
      super.streamTextChunkFromFrame(_frame(frame));

  @override
  String streamReasoningFromFrame(SseFrame frame) =>
      super.streamReasoningFromFrame(_frame(frame));

  SseFrame _frame(SseFrame frame) => SseFrame(
    eventType: frame.eventType,
    data: dashscopeChatPayload(frame.data, streaming: true),
  );
}
