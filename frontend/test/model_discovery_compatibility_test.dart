import 'dart:convert';
import 'dart:typed_data';

import 'package:asone_contracts/asone_contracts.dart';
import 'package:azruiyoi_community/services/model_discovery_service.dart';
import 'package:azruiyoi_community/services/model_endpoint.dart';
import 'package:azruiyoi_community/services/provider_adapters/anthropic_messages_adapter.dart';
import 'package:azruiyoi_community/services/provider_adapters/openai_chat_adapter.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

class _ModelServer implements HttpClientAdapter {
  _ModelServer(this.reply);

  final (int, Object) Function(RequestOptions) reply;
  final requests = <RequestOptions>[];
  List<String> get paths => requests.map((r) => r.uri.path).toList();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final (status, payload) = reply(options);
    return ResponseBody.fromString(
      jsonEncode(payload),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}

  ModelDiscoveryService get discovery {
    final dio = Dio()..httpClientAdapter = this;
    addTearDown(dio.close);
    return ModelDiscoveryService(dio: dio);
  }
}

void main() {
  for (final suffix in ['chat/completions', 'responses', 'messages']) {
    test('粘贴完整 $suffix 推理地址后在同一前缀下扫描', () async {
      final server = _ModelServer(
        (_) => (
          200,
          {
            'data': [
              {'id': 'chat'},
            ],
          },
        ),
      );
      await server.discovery.discoverModelsWithCredentials(
        baseUrl: 'https://v1.example/gateway/v1/$suffix/',
        apiKey: 'fixture',
      );
      expect(server.paths, ['/gateway/v1/models']);
      expect(
        server.requests.single.headers[suffix == 'messages'
            ? 'x-api-key'
            : 'Authorization'],
        isNotNull,
      );
    });
  }

  test('聊天请求区分域名和版本号，Anthropic 回退地址与主地址不同', () {
    expect(OpenAIChatAdapter().candidateEndpoints('https://v1.example/'), [
      'https://v1.example/v1/chat/completions',
      'https://v1.example/chat/completions',
    ]);
    expect(
      AnthropicMessagesAdapter().candidateEndpoints(
        'https://v1.example/gateway/v1/',
      ),
      [
        'https://v1.example/gateway/v1/messages',
        'https://v1.example/gateway/messages',
      ],
    );
  });

  for (final suffix in ['', '/v1/', '/v1beta']) {
    test('Gemini 扫描与聊天使用相同的版本路径 $suffix', () async {
      final server = _ModelServer(
        (_) => (
          200,
          {
            'models': [
              {
                'name': 'models/gemini-fast',
                'supportedGenerationMethods': ['generateContent'],
              },
              {'name': 'models/gemini-fast'},
              {
                'name': 'models/vector',
                'supportedGenerationMethods': ['embedContent'],
              },
            ],
          },
        ),
      );
      final result = await server.discovery.discoverModelsWithCredentials(
        baseUrl: 'https://models.example$suffix',
        apiKey: 'fixture',
        protocolType: ProtocolType.gemini,
      );
      expect(server.paths, ['/v1beta/models']);
      expect(server.requests.single.headers['x-goog-api-key'], 'fixture');
      expect(result.single['id'], 'gemini-fast');
    });
  }

  test('Anthropic 保留中转前缀且只添加一次版本号', () async {
    final server = _ModelServer(
      (_) => (
        200,
        {
          'data': [
            {'id': 'claude'},
          ],
        },
      ),
    );
    final result = await server.discovery.discoverModelsWithCredentials(
      baseUrl: 'https://models.example/relay/v1/',
      apiKey: 'fixture',
      protocolType: ProtocolType.anthropicMessages,
    );
    expect(server.paths, ['/relay/v1/models']);
    expect(server.requests.single.headers['x-api-key'], 'fixture');
    expect(result.single['id'], 'claude');
  });

  test('自定义服务跳过异常列表并清理重复和空白 ID', () async {
    final server = _ModelServer(
      (r) => r.uri.path == '/v1/models'
          ? (200, {'data': 'malformed'})
          : (
              200,
              {
                'data': [
                  null,
                  8,
                  {'id': 12},
                  {'id': ' '},
                  {'id': 'beta '},
                  {'id': 'beta'},
                  {'name': 'alpha'},
                  {'id': 'models/vendor'},
                ],
              },
            ),
    );
    final result = await server.discovery.discoverModelsWithCredentials(
      baseUrl: 'https://models.example',
      apiKey: 'fixture',
      protocolType: ProtocolType.openaiResponses,
    );
    expect(server.paths, ['/v1/models', '/models']);
    expect(result.map((item) => item['id']), [
      'alpha',
      'beta',
      'models/vendor',
    ]);
  });

  test('官方列表去重后仍保留首个模型的能力信息并过滤非聊天模型', () async {
    final server = _ModelServer(
      (_) => (
        200,
        {
          'data': [
            {'id': '  kimi-chat ', 'supports_image_in': true},
            {'id': 'kimi-chat'},
            {'id': 'embedding'},
            {'id': []},
          ],
        },
      ),
    );
    final result = await server.discovery.discoverProviderModels(
      'kimi',
      'fixture',
    );
    expect(result.single, {
      'id': 'kimi-chat',
      'capabilities': {'vision_input': 'supported'},
    });
  });

  for (final status in [401, 403, 429]) {
    test('自动模式不会重复发送相同的鉴权请求，也不会用后续 404 掩盖 $status', () async {
      final server = _ModelServer(
        (request) => (
          request.uri.path == '/v1/models' &&
                  request.headers.containsKey('Authorization')
              ? status
              : 404,
          {'error': 'do not echo fixture'},
        ),
      );
      await expectLater(
        server.discovery.discoverModelsWithCredentials(
          baseUrl: 'https://models.example',
          apiKey: 'fixture',
        ),
        throwsA(
          isA<ModelEndpointException>().having(
            (e) => e.message,
            'message',
            status == 429 ? '额度不足或请求受限，请检查账户额度' : '认证失败，请检查 API Key',
          ),
        ),
      );
      expect(
        server.requests
            .where((r) => r.headers.containsKey('Authorization'))
            .map((r) => r.uri.path),
        ['/v1/models', '/models'],
      );
    });
  }
}
