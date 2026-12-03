import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:asone_contracts/asone_contracts.dart';
import 'package:azruiyoi_community/local_core/core_database.dart';
import 'package:azruiyoi_community/services/model_endpoint.dart';
import 'package:azruiyoi_community/services/provider_adapters/adapter_helpers.dart';
import 'package:azruiyoi_community/services/provider_adapters/dashscope_text_adapter.dart';
import 'package:azruiyoi_community/services/provider_adapters/incremental_sse_decoder.dart';
import 'package:azruiyoi_community/services/provider_adapters/model_output_contract.dart';
import 'package:azruiyoi_community/services/provider_adapters/openai_chat_adapter.dart';
import 'package:azruiyoi_community/services/provider_adapters/protocol_client.dart';
import 'package:azruiyoi_community/services/user_facing_error_policy.dart';
import 'package:azruiyoi_community/public_core.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _ScriptedChatAdapter implements HttpClientAdapter {
  _ScriptedChatAdapter(this.responses, {this.statuses = const []});
  final List<String> responses;
  final List<int> statuses;
  final requests = <Map<String, Object?>>[];
  final optionsSeen = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    optionsSeen.add(options);
    requests.add(Map<String, Object?>.from(options.data as Map));
    return ResponseBody.fromString(
      responses[(requests.length - 1).clamp(0, responses.length - 1)],
      statuses.isEmpty
          ? 200
          : statuses[(requests.length - 1).clamp(0, statuses.length - 1)],
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

String _stream({
  String text = '',
  String reasoning = '',
  String? finish = 'stop',
  Map<String, Object?>? usage,
}) {
  final frames = [
    {
      'choices': [
        {
          'delta': {'content': text, 'reasoning_content': reasoning},
        },
      ],
    },
    if (finish != null)
      {
        'choices': [
          {'delta': <String, Object?>{}, 'finish_reason': finish},
        ],
      },
    if (usage != null) {'choices': const [], 'usage': usage},
  ];
  return '${frames.map((frame) => 'data: ${jsonEncode(frame)}\n\n').join()}'
      'data: [DONE]\n\n';
}

Future<
  ({
    PublicCore core,
    CoreDatabase database,
    String conversationId,
    _ScriptedChatAdapter adapter,
  })
>
_openChat(
  List<String> responses, {
  String providerId = 'openai',
  String model = 'test-model',
  String baseUrl = 'https://api.example.test/v1',
  String protocol = ProtocolType.openaiChat,
  List<int> statuses = const [],
}) async {
  final root = await Directory.systemTemp.createTemp('community-sync-');
  final database = CoreDatabase.forTesting(
    databaseFactory: databaseFactoryFfi,
    supportDirectoryProvider: () async => root,
  );
  final adapter = _ScriptedChatAdapter(responses, statuses: statuses);
  final dio = Dio()..httpClientAdapter = adapter;
  addTearDown(() async {
    dio.close(force: true);
    await database.close();
    await root.delete(recursive: true);
  });
  final core = PublicCore(database: database, chatDio: dio);
  await core.open();
  final service = await core.modelServices.createModelService({
    'name': '回归服务',
    'base_url': baseUrl,
    'api_key': 'test-key',
    'model': model,
    'provider_id': providerId,
    'protocol_type': protocol,
  });
  final assistant = await core.ensureAssistantForService(service);
  final conversation = await core.conversations.createConversation(
    '回归对话',
    assistantId: assistant.id,
  );
  return (
    core: core,
    database: database,
    conversationId: conversation.id,
    adapter: adapter,
  );
}

Future<String?> _send(
  PublicCore core,
  String conversationId, {
  void Function(String)? onDelta,
}) async {
  String? failure;
  await core.chat.send(
    conversationId: conversationId,
    content: '请回复',
    userAlreadyPersisted: false,
    onDelta: onDelta ?? (_) {},
    onDone: ({String? error}) => failure = error,
  );
  return failure;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  const qwenBase = 'https://dashscope.aliyuncs.com/compatible-mode/v1';
  const qwenRoute =
      'https://dashscope.aliyuncs.com/api/v1/services/aigc/text-generation/generation';

  Map<String, Object?> dashscopeReply(String text, String stop) => {
    'output': {
      'choices': [
        {
          'message': {'role': 'assistant', 'content': text},
          'finish_reason': stop,
        },
      ],
    },
    'usage': {'input_tokens': 30, 'output_tokens': 5},
  };

  test('自动优先原生协议，显式协议和完整接口不改写', () {
    expect(
      modelProtocolCandidates(baseUrl: qwenBase, modelId: 'qwen-plus').first,
      ProtocolType.dashscopeText,
    );
    expect(
      modelProtocolCandidates(
        baseUrl: 'https://relay.example.test/v1',
        modelId: 'claude-sonnet',
      ).first,
      ProtocolType.anthropicMessages,
    );
    expect(
      modelProtocolCandidates(
        baseUrl: qwenBase,
        modelId: 'qwen-plus',
        preference: ProtocolType.openaiChat,
      ),
      [ProtocolType.openaiChat],
    );
    expect(
      modelProtocolCandidates(
        baseUrl: '$qwenBase/chat/completions',
        modelId: 'qwen-plus',
      ),
      [ProtocolType.openaiChat],
    );
    expect(
      OpenAIChatAdapter().candidateEndpoints('$qwenBase/chat/completions'),
      ['$qwenBase/chat/completions'],
    );
  });

  test('DashScope 自动探测使用原生非流式请求', () async {
    final adapter = _ScriptedChatAdapter([
      jsonEncode(dashscopeReply('OK', 'stop')),
    ]);
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    final result = await ProtocolClient(dio: dio).resolveProtocol(
      baseUrl: qwenBase,
      apiKey: 'test-key',
      modelId: 'qwen-plus',
    );
    expect(result.success, isTrue);
    expect(result.protocol, ProtocolType.dashscopeText);
    expect(adapter.optionsSeen.single.uri.toString(), qwenRoute);
    expect(adapter.optionsSeen.single.headers['X-DashScope-SSE'], isNull);
    expect(adapter.requests.single['input'], isA<Map>());
    expect(
      adapter.requests.single['parameters'],
      containsPair('max_tokens', 128),
    );
    expect(result.textResult?.usage, containsPair('completion_tokens', 5));
  });

  test('DashScope 官方端点与正文格式一致，中转保留原有路由', () {
    final adapter = DashScopeTextAdapter();
    const official = 'https://dashscope.aliyuncs.com/api/v1';
    final textUrl = adapter.requestEndpoints(official, 'qwen3.7-max').single;
    final multiUrl = adapter.requestEndpoints(official, 'qwen4-max').single;
    expect(textUrl, endsWith('/text-generation/generation'));
    expect(multiUrl, endsWith('/multimodal-generation/generation'));
    expect(
      adapter
          .requestEndpoints('https://relay.example.test/api/v1', 'qwen4-max')
          .single,
      endsWith('/text-generation/generation'),
    );
    Object? content(String endpoint, Object input) {
      final body = adapter.transportPayload({
        'model': 'qwen4-max',
        'messages': [
          {'role': 'user', 'content': input},
        ],
      }, baseUrl: endpoint);
      return (body['input'] as Map)['messages'][0]['content'];
    }

    expect(
      content(textUrl, [
        {'type': 'text', 'text': '甲'},
        {'type': 'text', 'text': '乙'},
      ]),
      '甲乙',
    );
    expect(content(multiUrl, '甲'), [
      {'text': '甲'},
    ]);
  });

  test('中转不支持 DashScope 时自动回退原来的兼容协议', () async {
    final adapter = _ScriptedChatAdapter(
      [
        '{"error":{"message":"Unknown endpoint"}}',
        '{"choices":[{"message":{"content":"OK"},"finish_reason":"stop"}]}',
      ],
      statuses: [404, 200],
    );
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    final result = await ProtocolClient(dio: dio).resolveProtocol(
      baseUrl: 'https://relay.example.test/v1',
      apiKey: 'test-key',
      modelId: 'qwen-plus',
    );
    expect(result.success, isTrue);
    expect(result.protocol, ProtocolType.openaiChat);
    expect(adapter.optionsSeen.map((options) => options.uri.path), [
      '/api/v1/services/aigc/text-generation/generation',
      '/v1/chat/completions',
    ]);
  });

  test('DashScope 原生 SSE 增量展示并写入社区对话', () async {
    final fixture = await _openChat(
      [
        'data: ${jsonEncode(dashscopeReply('你', 'null'))}\n\n'
            'data: ${jsonEncode(dashscopeReply('好', 'stop'))}\n\n'
            'data: [DONE]\n\n',
      ],
      providerId: 'qwen',
      model: 'qwen-plus',
      baseUrl: qwenBase,
      protocol: ProtocolType.dashscopeText,
    );
    final deltas = StringBuffer();
    expect(
      await _send(fixture.core, fixture.conversationId, onDelta: deltas.write),
      isNull,
    );
    expect(deltas.toString(), '你好');
    final request = fixture.adapter.optionsSeen.single;
    expect(request.uri.toString(), qwenRoute);
    expect(request.headers['X-DashScope-SSE'], 'enable');
    final payload = fixture.adapter.requests.single;
    expect(payload['input'], isA<Map>());
    expect(payload['parameters'], containsPair('incremental_output', true));
    expect(payload.containsKey('messages'), isFalse);
    await fixture.database.close();
    final saved = (await fixture.core.messages.getMessages(
      fixture.conversationId,
    )).last;
    expect(saved.content, '你好');
    expect(saved.answerStatus, MessageAnswerStatus.completed);
  });

  test('社区实际聊天接受流式请求返回的完整 JSON', () async {
    final fixture = await _openChat([
      jsonEncode({
        'choices': [
          {
            'message': {'role': 'assistant', 'content': 'JSON 正文'},
            'finish_reason': 'stop',
          },
        ],
      }),
    ]);
    expect(await _send(fixture.core, fixture.conversationId), isNull);
    final messages = await fixture.core.messages.getMessages(
      fixture.conversationId,
    );
    expect(messages.last.content, 'JSON 正文');
    expect(messages.last.answerStatus, MessageAnswerStatus.completed);
  });

  test('助手设定和用户资料重开后进入实际请求且不读取其他助手资料', () async {
    final fixture = await _openChat([_stream(text: '已按设定回复')]);
    final core = fixture.core;
    final conversation = (await core.repository.getConversation(
      fixture.conversationId,
    ))!;
    final assistantId = conversation.assistantId!;
    await core.assistants.updateAssistant(assistantId, {
      'system_prompt': '当前助手专属系统设定',
      'communication_style': '用简洁中文交流',
      'behavior_boundaries': '重要决定先确认',
    });
    await core.assistants.updateUserProfile(
      assistantId,
      userProfile: '当前用户资料：喜欢爵士乐',
    );
    final other = await core.assistants.createAssistant(name: '另一个助手');
    await core.assistants.updateUserProfile(
      other.id,
      userProfile: '其他助手专属资料不得出现',
    );
    await fixture.database.close();
    expect(await _send(core, fixture.conversationId), isNull);
    final messages = fixture.adapter.requests.last['messages'] as List;
    final system = messages.where((item) => (item as Map)['role'] == 'system');
    for (final expected in [
      '当前助手专属系统设定',
      '用简洁中文交流',
      '重要决定先确认',
      '当前用户资料：喜欢爵士乐',
    ]) {
      expect(system.toString(), contains(expected));
    }
    expect(system.toString(), isNot(contains('其他助手专属资料不得出现')));
    await core.assistants.updateAssistant(assistantId, {
      'system_prompt': '',
      'communication_style': '',
      'behavior_boundaries': '',
    });
    await core.assistants.updateUserProfile(assistantId, userProfile: '');
    expect(await _send(core, fixture.conversationId), isNull);
    final cleared = (fixture.adapter.requests.last['messages'] as List).where(
      (item) => (item as Map)['role'] == 'system',
    );
    expect(cleared, isEmpty);
  });

  for (final body in [
    '{"error":{"message":"Your request was rejected by the safety system. safety_violations=[content] support: test-key"}}',
    '{"error":{"type":"server_error","reason_code":" MODERATION_BLOCKED ","message":"blocked"}}',
  ]) {
    test('503 审核拒绝不重试，写入明确且脱敏的提示', () async {
      final fixture = await _openChat([body], statuses: [503]);
      expect(
        await _send(fixture.core, fixture.conversationId),
        UserFacingErrorPolicy.contentPolicyRejected,
      );
      expect(fixture.adapter.requests, hasLength(1));
      await fixture.database.close();
      final saved = (await fixture.core.messages.getMessages(
        fixture.conversationId,
      )).last;
      expect(saved.answerStatus, MessageAnswerStatus.failed);
      expect(saved.failureHint, UserFacingErrorPolicy.contentPolicyRejected);
    });
  }

  test('Gemini SSE 审核终止保留部分正文但不算成功', () async {
    final fixture = await _openChat(
      [
        'data: {"candidates":[{"content":{"parts":[{"text":"收到的部分正文"}]}}]}\n\n'
            'data: {"candidates":[{"finishReason":"SAFETY"}]}\n\n',
      ],
      model: 'gemini-test',
      protocol: ProtocolType.gemini,
    );
    expect(
      await _send(fixture.core, fixture.conversationId),
      UserFacingErrorPolicy.contentPolicyRejected,
    );
    expect(fixture.adapter.requests, hasLength(1));
    final saved = (await fixture.core.messages.getMessages(
      fixture.conversationId,
    )).last;
    expect(saved.content, '收到的部分正文');
    expect(saved.answerStatus, MessageAnswerStatus.failed);
    expect(saved.failureHint, UserFacingErrorPolicy.contentPolicyRejected);
  });

  test('审核拒绝优先于非流式结构化参数回退，诊断不回显 Key', () async {
    final adapter = _ScriptedChatAdapter(
      [
        '{"error":{"reason_code":"content_safety","message":"Your request was rejected by our safety system. unsupported response_format. safety_violations=[content] support: test-key"}}',
      ],
      statuses: [400],
    );
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    final result = await ProtocolClient(dio: dio).completeForContract(
      adapter: OpenAIChatAdapter(),
      baseUrl: 'https://relay.example.test/v1',
      apiKey: 'test-key',
      modelId: 'test-model',
      providerId: 'custom',
      adapterVersion: 1,
      configurationFingerprint: '',
      capabilityProfile: const ModelCapabilityProfile(
        textVerdict: 'supported',
        structuredVerdict: 'supported',
        structuredTransport: StructuredOutputTransport.jsonObject,
      ),
      messages: const [
        {'role': 'user', 'content': '整理本轮内容'},
      ],
      contract: const ModelOutputContract.structuredJson(
        schemaName: 'test_result',
        schema: {'type': 'object'},
      ),
    );
    expect(result.success, isFalse);
    expect(result.diagnosis.errorCode, 'CONTENT_POLICY_VIOLATION');
    expect(result.diagnosis.structuredTransport, 'jsonObject');
    expect(result.diagnosis.detail, isNot(contains('test-key')));
    expect(adapter.requests, hasLength(1));
  });

  test('HTTP 200 内嵌审核拒绝不尝试其他协议', () async {
    final adapter = _ScriptedChatAdapter([
      '{"error":{"code":"content_filter","message":"blocked"}}',
    ]);
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    final result = await ProtocolClient(dio: dio).resolveProtocol(
      baseUrl: 'https://relay.example.test/v1',
      apiKey: 'test-key',
      modelId: 'test-model',
    );
    expect(result.success, isFalse);
    expect(result.diagnosis.errorCode, 'CONTENT_POLICY_VIOLATION');
    expect(adapter.requests, hasLength(1));
  });

  test('聊天只估算异常的输入计数，保留独立可信的输出计数', () async {
    final fixture = await _openChat([
      _stream(
        text: '正文',
        usage: {'prompt_tokens': -1, 'completion_tokens': 57},
      ),
    ]);
    expect(await _send(fixture.core, fixture.conversationId), isNull);
    await fixture.database.close();
    final ledger = await fixture.database.open();
    final record = (await ledger.query('token_usage_records')).single;
    expect(record['input_tokens'], greaterThan(0));
    expect(record['output_tokens'], 57);
    expect(record['is_estimated'], 1);
  });

  test('群聊实际落库的用量归入对话而不混入功能统计', () async {
    final fixture = await _openChat([
      _stream(
        text: '第一位',
        usage: {'prompt_tokens': 40, 'completion_tokens': 5},
      ),
      _stream(
        text: '第二位',
        usage: {'prompt_tokens': 60, 'completion_tokens': 7},
      ),
    ]);
    final core = fixture.core;
    final first = (await core.modelServices.getModelServices()).single;
    final second = await core.modelServices.createModelService({
      'name': '群聊第二个模型',
      'base_url': 'https://relay.example.test/v1',
      'api_key': 'test-key',
      'model': 'test-second',
      'protocol_type': ProtocolType.openaiChat,
    });
    final room = await core.groupChat.createRoom(
      title: '用量测试群',
      serviceIds: [first.id, second.id],
    );
    final messages = await core.groupChat.sendUserMessage(
      roomId: room.roomId,
      content: '大家好',
    );
    expect(messages.map((message) => message.content), ['大家好', '第一位', '第二位']);
    final records = await core.tokenUsage.getDetailedRecords(taskType: 'chat');
    expect(records.map((r) => r.taskType), ['group_chat', 'group_chat']);
    final summary = await core.tokenUsage.getSummaryByType(taskType: 'chat');
    expect(summary.inputTokens, 100);
    expect(summary.outputTokens, 12);
    final daily = await core.tokenUsage.getDailyUsageByType(taskType: 'chat');
    expect(daily.fold(0, (sum, day) => sum + day.totalTokens), 112);
    expect(
      await core.tokenUsage.getDetailedRecords(taskType: 'function'),
      isEmpty,
    );
  });

  test('社区实际聊天只修正明确拒绝的参数，保留额度并复用成功策略', () async {
    final fixture = await _openChat(
      [
        jsonEncode({
          'error': {
            'message':
                'Unknown parameter max_tokens; use max_completion_tokens',
          },
        }),
        _stream(text: '修正成功'),
      ],
      statuses: [400, 200],
      model: 'parameter-repair-model',
    );
    expect(await _send(fixture.core, fixture.conversationId), isNull);
    expect(fixture.adapter.requests, hasLength(2));
    expect(fixture.adapter.requests.first['max_tokens'], 2048);
    expect(fixture.adapter.requests.last.containsKey('max_tokens'), isFalse);
    expect(fixture.adapter.requests.last['max_completion_tokens'], 2048);
    expect(await _send(fixture.core, fixture.conversationId), isNull);
    expect(fixture.adapter.requests, hasLength(3));
    expect(fixture.adapter.requests.last['max_completion_tokens'], 2048);
  });

  test('网关用503返回余额异常时不自动重试，保留账户提示', () async {
    final fixture = await _openChat(
      [
        jsonEncode({
          'error': {'message': 'insufficient balance'},
        }),
      ],
      statuses: [503],
    );
    final completion = await _send(fixture.core, fixture.conversationId);
    expect(completion, '请检查服务商账户、余额或额度。');
    expect(
      UserFacingErrorPolicy.failureHintFor(completion!),
      '请检查服务商账户、余额或额度。',
    );
    expect(fixture.adapter.requests, hasLength(1));
    final messages = await fixture.core.messages.getMessages(
      fixture.conversationId,
    );
    expect(messages.last.answerStatus, MessageAnswerStatus.failed);
    expect(messages.last.failureHint, '请检查服务商账户、余额或额度。');
  });

  test('社区实际聊天累计全文只展示和持久化一次', () async {
    final fixture = await _openChat([
      'data: {"choices":[{"message":{"content":"第一段"}}]}\n\n'
          'data: {"choices":[{"message":{"content":"第一段第二段"},"finish_reason":"stop"}]}\n\n'
          'data: [DONE]\n\n',
    ]);
    final deltas = StringBuffer();
    expect(
      await _send(fixture.core, fixture.conversationId, onDelta: deltas.write),
      isNull,
    );
    expect(deltas.toString(), '第一段第二段');
    final messages = await fixture.core.messages.getMessages(
      fixture.conversationId,
    );
    expect(messages.last.content, '第一段第二段');
    expect(messages.last.answerStatus, MessageAnswerStatus.completed);
  });

  for (final shape in ['partial', 'reasoning', 'empty']) {
    test('输出上限 $shape 保留正确提示并在重开数据库后仍为失败', () async {
      final text = shape == 'partial' ? '已经收到的正文' : '';
      final fixture = await _openChat(
        [
          _stream(
            text: text,
            reasoning: shape == 'reasoning' ? '思考内容' : '',
            finish: 'length',
          ),
        ],
        providerId: 'deepseek',
        model: 'deepseek-flash',
      );
      final error = await _send(fixture.core, fixture.conversationId);
      expect(error, contains('finish_reason:length'));
      expect(fixture.adapter.requests, hasLength(1));
      final hint = switch (shape) {
        'partial' => UserFacingErrorPolicy.outputLengthLimited,
        'reasoning' => UserFacingErrorPolicy.reasoningLengthLimited,
        _ => UserFacingErrorPolicy.outputLengthWithoutBody,
      };
      expect(UserFacingErrorPolicy.failureHintFor(error), hint);
      await fixture.database.close();
      final database = await fixture.database.open();
      final stored = await database.query(
        'messages',
        where: 'conversation_id = ? AND role = ?',
        whereArgs: [fixture.conversationId, 'assistant'],
      );
      expect(stored, hasLength(1));
      expect(stored.single['content'], text);
      expect(stored.single['answer_status'], 'failed');
      expect(stored.single['failure_hint'], hint);
    });
  }

  test('DeepSeek 正常结束但仅有思考时恢复一次，保留成功正文', () async {
    final fixture = await _openChat(
      [
        _stream(reasoning: '第一次思考', usage: {'prompt_tokens': 1000}),
        _stream(text: '恢复后的正文', usage: {'completion_tokens': 5}),
      ],
      providerId: 'deepseek',
      model: 'deepseek-flash',
    );
    expect(await _send(fixture.core, fixture.conversationId), isNull);
    expect(fixture.adapter.requests, hasLength(2));
    expect(fixture.adapter.requests.first.containsKey('thinking'), isFalse);
    expect(fixture.adapter.requests.last['thinking'], {'type': 'disabled'});
    final messages = await fixture.core.messages.getMessages(
      fixture.conversationId,
    );
    expect(messages.last.content, '恢复后的正文');
    expect(messages.last.reasoning, isNot(contains('第一次思考')));
    final db = await fixture.database.open();
    final usage = (await db.query('token_usage_records')).single;
    expect(usage['input_tokens'], greaterThan(1000));
    expect(usage['output_tokens'], greaterThan(5));
    expect(usage['request_count'], 2);
    expect(usage['is_estimated'], 1);
  });

  for (final finish in [null, 'content_filter']) {
    test('DeepSeek 未确认正常结束 $finish 时不自动恢复', () async {
      final fixture = await _openChat([
        _stream(reasoning: '思考内容', finish: finish),
      ], providerId: 'deepseek');
      expect(await _send(fixture.core, fixture.conversationId), isNotNull);
      expect(fixture.adapter.requests, hasLength(1));
    });
  }

  test('自定义服务不会仅因模型名是 DeepSeek 就应用原生恢复参数', () {
    expect(
      reasoningOnlyRecoveryPayload(
        providerId: 'custom',
        modelId: 'deepseek-flash',
        protocolType: ProtocolType.openaiChat,
      ),
      isEmpty,
    );
    expect(
      reasoningOnlyRecoveryPayload(
        providerId: 'deepseek',
        modelId: 'future-name',
        protocolType: ProtocolType.openaiChat,
      ),
      {
        'thinking': {'type': 'disabled'},
      },
    );
    expect(
      reasoningOnlyRecoveryPayload(
        providerId: 'deepseek',
        modelId: 'deepseek-flash',
        protocolType: ProtocolType.gemini,
      ),
      isEmpty,
    );
  });

  test('SSE 的 DONE 保留正常终态和最后一帧正文', () async {
    final adapter = OpenAIChatAdapter();
    final result = await decodeIncrementalSse(
      adapter: adapter,
      stream: Stream.value(
        utf8.encode(
          'data: {"choices":[{"delta":{"content":"最后一段"},"finish_reason":"stop"}]}\n\n'
          'data: [DONE]\n\n',
        ),
      ),
    );
    expect(result.receivedDone, isTrue);
    expect(result.terminal.reason, 'finish_reason:stop');
    expect(adapter.streamTextChunkFromFrame(result.frames.single).text, '最后一段');
  });

  test('端点成功后复用，配置变化独立探测，缓存端点404后重新发现', () async {
    final paths = <String>[];
    var changedRoute = false;
    final dio = Dio()
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            paths.add(request.path);
            final isVersioned = request.path.contains('/v1/');
            if (isVersioned != changedRoute) {
              handler.reject(
                DioException(
                  requestOptions: request,
                  response: Response(
                    requestOptions: request,
                    statusCode: 404,
                    data: {
                      'error': {'message': 'missing'},
                    },
                  ),
                ),
              );
            } else {
              handler.resolve(
                Response(
                  requestOptions: request,
                  statusCode: 200,
                  data: {
                    'choices': [
                      {
                        'message': {'content': 'OK'},
                      },
                    ],
                  },
                ),
              );
            }
          },
        ),
      );
    addTearDown(() => dio.close(force: true));
    Future<void> send({
      String model = 'test-model',
      String scope = '',
      String key = 'test-key',
      String? routeHeader,
    }) async {
      final result = await ProtocolClient(dio: dio, configurationScope: scope)
          .completeWithPayload(
            adapter: OpenAIChatAdapter(),
            baseUrl: 'https://api.example.test',
            apiKey: key,
            modelId: model,
            payload: {'model': model, 'messages': <Object>[]},
            requestHeaders: {
              'Idempotency-Key': '${paths.length}',
              if (routeHeader != null) 'X-Route': routeHeader,
            },
          );
      expect(result.success, isTrue);
    }

    await send();
    expect(paths, hasLength(2));
    await send();
    expect(paths, hasLength(3));
    expect(paths.last, paths[1]);
    for (final change in ['model', 'scope', 'key', 'header']) {
      final before = paths.length;
      await send(
        model: change == 'model' ? 'other-model' : 'test-model',
        scope: change == 'scope' ? 'other-service' : '',
        key: change == 'key' ? 'other-key' : 'test-key',
        routeHeader: change == 'header' ? 'other-route' : null,
      );
      expect(paths.length, before + 2);
    }
    changedRoute = true;
    final before = paths.length;
    await send();
    expect(paths.length, before + 2);
    expect(paths.last, contains('/v1/'));
    await send();
    expect(paths.length, before + 3);
  });
}
