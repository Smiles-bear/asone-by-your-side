import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:asone_contracts/asone_contracts.dart';
import 'package:azruiyoi_community/local_core/core_database.dart';
import 'package:azruiyoi_community/local_core/message_version_service.dart';
import 'package:azruiyoi_community/community_attachments.dart';
import 'package:azruiyoi_community/services/model_endpoint.dart';
import 'package:azruiyoi_community/services/provider_adapters/adapter_registry.dart';
import 'package:azruiyoi_community/services/provider_adapters/protocol_client.dart';
import 'package:azruiyoi_community/services/user_facing_error_policy.dart';
import 'package:azruiyoi_community/community_media.dart';
import 'package:azruiyoi_community/community_service_page.dart';
import 'package:azruiyoi_community/community_services.dart';
import 'package:azruiyoi_community/community_tools.dart';
import 'package:azruiyoi_community/mcp/mcp_client.dart';
import 'package:azruiyoi_community/public_core.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _key = 'test-service-token';
ServiceProfile _profile(
  ServiceKind kind, {
  String address = 'https://service.example/v1',
  List<MCPToolSpec> tools = const [],
}) => ServiceProfile(
  kind: kind,
  address: address,
  key: _key,
  model: 'fixture-model',
  voice: 'fixture-voice',
  tools: tools,
);

class _Adapter implements HttpClientAdapter {
  _Adapter(this.responses);
  final List<List<int>> responses;
  final requests = <RequestOptions>[];
  final bodies = <String>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? body,
    Future<void>? cancel,
  ) async {
    requests.add(options);
    final bytes = body == null
        ? <int>[]
        : await body.expand((chunk) => chunk).toList();
    bodies.add(utf8.decode(bytes, allowMalformed: true));
    return ResponseBody.fromBytes(
      responses.removeAt(0),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/octet-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

Future<({PublicCore core, Assistant assistant, String id, Directory root})>
_setup([Dio? dio]) async {
  sqfliteFfiInit();
  final root = await Directory.systemTemp.createTemp('community-free-');
  final db = CoreDatabase.forTesting(
    databaseFactory: databaseFactoryFfi,
    supportDirectoryProvider: () async => root,
  );
  final core = PublicCore(database: db, chatDio: dio);
  await core.open();
  final service = await core.modelServices.createModelService({
    'name': '模型',
    'base_url': 'https://models.example/v1',
    'api_key': 'fixture-chat',
    'model': 'fixture-chat',
    'protocol_type': ProtocolType.openaiChat,
  });
  final assistant = await core.ensureAssistantForService(service);
  final conv = await core.conversations.createConversation(
    '单聊',
    assistantId: assistant.id,
  );
  addTearDown(() async {
    await CommunityServices(assistant.id).clear();
    await db.close();
    await root.delete(recursive: true);
  });
  return (core: core, assistant: assistant, id: conv.id, root: root);
}

List<int> _stream(Map<String, dynamic> delta, String finish) => utf8.encode(
  'data: ${jsonEncode({
    'choices': [
      {'index': 0, 'delta': delta, 'finish_reason': finish},
    ],
  })}\n\ndata: [DONE]\n\n',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('点名发送附件仅调用目标助手且不带私聊，搜索只限当前成员的可见群消息', () async {
    final adapter = _Adapter([
      _stream({'content': '已阅读'}, 'stop'),
      _stream({'content': '第二次'}, 'stop'),
    ]);
    final f = await _setup(Dio()..httpClientAdapter = adapter);
    final second = await f.core.repository.createAssistant(
      name: '成员甲',
      modelServiceId: f.assistant.modelServiceId,
      mainModel: 'fixture-chat',
    );
    final room = await f.core.groupChat.createAssistantRoom(
      title: '公开群',
      participantAssistantIds: [second.id, f.assistant.id],
    );
    await f.core.messages.saveMessage(f.id, 'user', '私聊中的秘密');
    final file = await File(
      '${f.root.path}/group.txt',
    ).writeAsString('群文件内容XYZ');
    final messages = await f.core.groupRoundEngine.sendWithFiles(
      roomId: room.roomId,
      target: f.assistant.id,
      content: '群内附件测试',
      attach: (repo, id) async {
        await repo.attachLocalFile(
          messageId: id,
          sourcePath: file.path,
          originalName: 'group.txt',
          mimeType: 'text/plain',
        );
        await repo.attachLink(messageId: id, url: 'https://example.org/group');
      },
    );
    expect(messages.last.speakerAssistantId, f.assistant.id);
    expect(adapter.bodies.single, contains('群文件内容XYZ'));
    expect(adapter.bodies.single, contains('https://example.org/group'));
    expect(adapter.bodies.single, isNot(contains('私聊中的秘密')));
    expect(await f.core.groupChat.searchVisible('outsider', '附件'), '[]');
    expect(
      await f.core.groupChat.searchVisible(second.id, '附件'),
      contains('群内附件测试'),
    );
    await f.core.groupRoundEngine.remove(messages.first.messageId);
    expect(await f.core.groupChat.searchVisible(second.id, '附件'), '[]');
  });

  test('助手对话设置写入实际请求，连续回复保留分段', () async {
    final adapter = _Adapter([
      _stream({'content': '好的。今天见！'}, 'stop'),
    ]);
    final f = await _setup(Dio()..httpClientAdapter = adapter);
    await f.core.repository.updateAssistant(f.assistant.id, {
      'context_window': 12000,
      'max_output_tokens': 777,
      'reply_mode': 'continuous',
    });
    final turn = await f.core.chatContext.compileTurnContext(
      conversationId: f.id,
      query: '早',
    );
    expect(turn.context['context_window'], 12000);
    expect(turn.context['max_output_tokens'], 777);
    await f.core.chat.send(
      conversationId: f.id,
      content: '早',
      userAlreadyPersisted: false,
      onDelta: (_) {},
      onDone: ({String? error}) => expect(error, isNull),
    );
    expect(adapter.bodies.single, contains('连续消息'));
    expect(adapter.bodies.single, contains('777'));
    final last = (await f.core.messages.getMessages(f.id)).last;
    expect(await f.core.messages.getMessageSegments(last.id), isNotEmpty);
  });

  test('多个 MCP 可授权同名工具，删除一个保留另一个，拒绝危险请求头', () async {
    final f = await _setup();
    final store = CommunityServices(f.assistant.id);
    final tool = MCPToolSpec.fromJson({
      'name': 'lookup',
      'description': '查询',
      'inputSchema': {'type': 'object', 'properties': {}},
    });
    await store.save(_profile(ServiceKind.mcp, tools: [tool]));
    final second = ServiceProfile(
      kind: ServiceKind.mcp,
      address: 'https://second.example/mcp',
      extraHeaders: const {'X-API-Key': 'custom-token'},
      tools: [tool],
    );
    await store.save(second);
    expect(await store.mcpProfiles(), hasLength(2));
    expect(
      (await store.mcpProfiles()).last.headers['X-API-Key'],
      'custom-token',
    );
    await store.removeMcp(second.address);
    expect(
      (await store.mcpProfiles()).single.address,
      _profile(ServiceKind.mcp).address,
    );
    expect(
      () => ServiceProfile.parseHeaders('{"Host":"bad.example"}'),
      throwsA(isA<ModelEndpointException>()),
    );
    expect(
      () => ServiceProfile.parseHeaders('{"x":"a\\nb"}'),
      throwsA(isA<ModelEndpointException>()),
    );
  });

  test('按确认发送搜索词，联网结果回到对话，不携带聊天密钥', () async {
    final adapter = _Adapter([
      _stream({
        'tool_calls': [
          {
            'index': 0,
            'id': 'search-1',
            'type': 'function',
            'function': {'name': 'search_web', 'arguments': '{"query":"如一"}'},
          },
        ],
      }, 'tool_calls'),
      _stream({'content': '搜索完成'}, 'stop'),
    ]);
    final f = await _setup(Dio()..httpClientAdapter = adapter);
    final store = CommunityServices(f.assistant.id);
    await store.enableBasic(true);
    final cancel = CancelToken();
    bool approved = false;
    final tools = CommunityTools(
      services: store,
      repository: f.core.repository,
      conversationId: f.id,
      cancel: cancel,
      approve: (name, destination, args) async {
        approved = destination.contains('bing.com');
        return approved;
      },
      clientFactory: () => MockClient((req) async {
        expect(approved, isTrue);
        expect(req.url.queryParameters['q'], '如一');
        expect(req.headers.containsKey('authorization'), isFalse);
        return http.Response.bytes(
          utf8.encode(
            '<rss><channel><item><title>查询标题</title><link>https://example.org/search</link></item></channel></rss>',
          ),
          200,
        );
      }),
    );
    await f.core
        .chatWithTools(tools)
        .send(
          conversationId: f.id,
          content: '请联网',
          userAlreadyPersisted: false,
          cancelToken: cancel,
          onDelta: (_) {},
          onDone: ({String? error}) => expect(error, isNull),
        );
    expect(approved, isTrue);
    expect(adapter.bodies.last, contains('查询标题'));
  });

  test('扫描生图模型并以 multipart 提交选中参考图', () async {
    final f = await _setup();
    const png =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';
    final adapter = _Adapter([
      utf8.encode('{"data":[{"id":"image-test"}]}'),
      utf8.encode('{"data":[{"b64_json":"$png"}]}'),
    ]);
    final media = CommunityMedia(dio: Dio()..httpClientAdapter = adapter);
    addTearDown(media.close);
    final config = _profile(ServiceKind.image);
    expect(await media.models(config, CancelToken()), ['image-test']);
    final file = await File(
      '${f.root.path}/private-name.png',
    ).writeAsBytes(base64Decode(png));
    await media.generate(
      config,
      '蓝色',
      '',
      CancelToken(),
      approveDownload: (_) async => false,
      reference: file,
    );
    expect(adapter.requests.first.uri.path, '/v1/models');
    expect(adapter.requests.last.uri.path, '/v1/images/edits');
    expect(adapter.bodies.last, contains('name="image"'));
    expect(adapter.bodies.last, isNot(contains('private-name')));
  });

  test('群成员可以直接发言、编辑回复、重新生成、切换旧版本', () async {
    final adapter = _Adapter([
      _stream({'content': '初版回答'}, 'stop'),
      _stream({'content': '新版本'}, 'stop'),
    ]);
    final f = await _setup(Dio()..httpClientAdapter = adapter);
    final other = await f.core.repository.createAssistant(
      name: '成员乙',
      modelServiceId: f.assistant.modelServiceId,
      mainModel: 'fixture-chat',
    );
    final room = await f.core.groupChat.createAssistantRoom(
      title: '测试群',
      participantAssistantIds: [f.assistant.id, other.id],
    );
    final engine = f.core.groupRoundEngine;
    final first = (await engine.mention(room.roomId, other.id)).last;
    expect(first.speakerAssistantId, other.id);
    expect(first.content, '初版回答');
    await engine.editAssistantMessage(
      messageId: first.messageId,
      content: '编辑后',
    );
    expect(
      (await f.core.groupMessages.getMessage(first.messageId))!.content,
      '编辑后',
    );
    await engine.regenerateAssistantMessage(first.messageId);
    final versions = await engine.listAnswerVersions(first.messageId);
    expect(versions.length, 2);
    await engine.switchVersion(first.messageId, versions.first.answerVersionId);
    expect(
      (await f.core.groupMessages.getMessage(first.messageId))!.content,
      '编辑后',
    );
  });

  test('MCP JSON 导入保持关闭且不覆盖，拒绝本地命令和非加密远程地址', () async {
    final f = await _setup();
    final store = CommunityServices(f.assistant.id);
    const json =
        '{"mcpServers":{"示例":{"url":"https://example.org/mcp","headers":{"X-Key":"test-token"}}}}';
    expect(await store.importMcp(json), 1);
    expect(await store.importMcp(json), 0);
    final p = (await store.mcpProfiles()).single;
    expect(p.enabled, isFalse);
    expect(p.tools, isEmpty);
    expect(p.headers['X-Key'], 'test-token');
    await expectLater(
      store.importMcp('{"mcpServers":{"bad":{"command":"unsupported"}}}'),
      throwsFormatException,
    );
    await expectLater(
      store.importMcp(json.replaceFirst('https://', 'http://')),
      throwsA(isA<ModelEndpointException>()),
    );
    expect((await store.mcpProfiles()).length, 1);
  });

  test('两名助手共用一个服务时，按选中顺序建群并能调整发言顺序', () async {
    final f = await _setup();
    final second = await f.core.repository.createAssistant(
      name: '另一名',
      modelServiceId: f.assistant.modelServiceId,
      mainModel: 'fixture-chat',
    );
    final ids = [second.id, f.assistant.id];
    final room = await f.core.groupChat.createAssistantRoom(
      title: '群聊',
      participantAssistantIds: ids,
    );
    final rooms = f.core.groupRooms;
    expect(
      (await rooms.getParticipants(room.roomId)).map((p) => p.assistantId),
      ids,
    );
    await rooms.updateSettings(
      roomId: room.roomId,
      title: '新群名',
      roomInstruction: '依次发言',
      sequentialEnabled: false,
      manualMentionEnabled: true,
      participantOrder: ids.reversed.toList(),
    );
    expect(
      (await rooms.getParticipants(room.roomId)).map((p) => p.assistantId),
      ids.reversed,
    );
    expect((await rooms.getRoom(room.roomId))!.sequentialEnabled, isFalse);
    await expectLater(
      f.core.groupChat.createAssistantRoom(
        title: '群聊',
        participantAssistantIds: [second.id, second.id],
      ),
      throwsArgumentError,
    );
  });

  test('发送的文档和链接进入模型请求且不暴露本地路径', () async {
    final adapter = _Adapter([
      _stream({'content': '看到了'}, 'stop'),
    ]);
    final f = await _setup(Dio()..httpClientAdapter = adapter);
    final file = await File(
      '${f.root.path}/input.txt',
    ).writeAsString('测试文档123');
    final id = await persistUserAttachments(f.core, f.id, '查看附件', [
      PendingChatAttachment(
        kind: 'file',
        name: 'input.txt',
        mimeType: 'text/plain',
        path: file.path,
      ),
      const PendingChatAttachment(
        kind: 'link',
        name: 'example.org',
        url: 'https://example.org/path',
      ),
    ]);
    await f.core.chat.send(
      conversationId: f.id,
      content: '查看附件',
      userAlreadyPersisted: true,
      cutoffMessageId: id,
      onDelta: (_) {},
      onDone: ({String? error}) => expect(error, isNull),
    );
    expect(adapter.bodies.single, contains('测试文档123'));
    expect(adapter.bodies.single, contains('https://example.org/path'));
    expect(adapter.bodies.single, isNot(contains(f.root.path)));
    expect(
      (await f.core.messages.getMessages(
        f.id,
      )).where((m) => m.role == MessageRole.user),
      hasLength(1),
    );
  });

  test('重新生成使用原用户消息，切换旧版本可恢复后续对话', () async {
    final adapter = _Adapter([
      _stream({'content': '新回答'}, 'stop'),
    ]);
    final f = await _setup(Dio()..httpClientAdapter = adapter);
    final repo = f.core.messages;
    final source = await repo.saveMessage(f.id, 'user', '你好');
    final answer = await repo.saveMessage(f.id, 'assistant', '旧回答');
    await repo.saveMessage(f.id, 'user', '后来的消息');
    final versions = MessageVersionService(coreDatabase: f.core.database);
    final version = await versions.startStreamingAnswer(messageId: answer.id);
    await f.core.chat.send(
      conversationId: f.id,
      content: source.content,
      userAlreadyPersisted: true,
      cutoffMessageId: source.id,
      assistantMessageId: answer.id,
      answerVersionId: version.answerVersionId,
      onDelta: (_) {},
      onDone: ({String? error}) => expect(error, isNull),
    );
    expect(adapter.bodies.single, isNot(contains('后来的消息')));
    expect((await repo.getMessages(f.id)).map((m) => m.content), ['你好', '新回答']);
    final old = (await versions.getAnswerVersions(
      answer.id,
    )).singleWhere((v) => v.content == '旧回答');
    await versions.switchToAnswerVersion(
      messageId: answer.id,
      answerVersionId: old.answerVersionId,
    );
    expect((await repo.getMessages(f.id)).map((m) => m.content), [
      '你好',
      '旧回答',
      '后来的消息',
    ]);
  });

  test('助手从任一入口删除后，统一清理独立服务配置与授权', () async {
    SharedPreferences.setMockInitialValues({});
    final f = await _setup();
    final services = CommunityServices(f.assistant.id);
    await services.save(_profile(ServiceKind.speech));
    await services.save(_profile(ServiceKind.image));
    await services.enableBasic(true);
    await f.core.assistants.deleteAssistant(f.assistant.id);
    expect(await f.core.assistants.getAssistant(f.assistant.id), isNull);
    for (final kind in ServiceKind.values) {
      expect(await services.read(kind), isNull);
    }
    expect(await services.basicTools, isFalse);
  });

  const gateway =
      '{"detail":{"error":{"code":"upstream_error",'
      '"type":"xlh_gateway_error","xlh":{"upstream":"上游网络错误: ReadTimeout"}}}}';

  test('兼容网关的 HTTP 200 读取超时，保留额度错误和普通回复的区别', () async {
    final adapter = _Adapter([
      utf8.encode(gateway),
      utf8.encode(gateway.replaceFirst('"xlh":', '"message":"额度不足","xlh":')),
      _stream({'content': gateway}, 'stop'),
    ]);
    final client = ProtocolClient(dio: Dio()..httpClientAdapter = adapter);
    Future<ProtocolStreamResult> send() => client.streamText(
      adapter: AdapterRegistry.instance.get(ProtocolType.openaiChat),
      baseUrl: 'https://models.example/v1',
      apiKey: _key,
      modelId: 'fixture-chat',
      messages: const [
        {'role': 'user', 'content': '你好'},
      ],
    );
    final timeout = await send();
    expect(timeout.diagnosis.errorCode, 'TRANSIENT_UPSTREAM');
    expect(timeout.diagnosis.detail, 'upstream_read_timeout');
    expect((await send()).diagnosis.errorCode, isNot('TRANSIENT_UPSTREAM'));
    expect((await send()).text, gateway);
  });

  test('单聊上游超时给出明确提示，无重复发送', () async {
    final adapter = _Adapter([utf8.encode(gateway)]);
    final f = await _setup(Dio()..httpClientAdapter = adapter);
    String? failure;
    await f.core.chat.send(
      conversationId: f.id,
      content: '你好',
      userAlreadyPersisted: false,
      cancelToken: CancelToken(),
      onDelta: (_) {},
      onDone: ({String? error}) => failure = error,
    );
    expect(adapter.requests, hasLength(1));
    expect(
      UserFacingErrorPolicy.failureHintFor(failure),
      UserFacingErrorPolicy.upstreamReadTimeout,
    );
  });

  test('媒体服务地址兼容根路径、完整端点与中转前缀，密钥不能嵌入地址', () {
    expect(
      _profile(
        ServiceKind.speech,
        address: 'https://test.example',
      ).endpoint.path,
      '/v1/audio/speech',
    );
    expect(
      _profile(
        ServiceKind.transcript,
        address: 'https://test.example/relay/v1/audio/transcriptions/',
      ).endpoint.path,
      '/relay/v1/audio/transcriptions',
    );
    expect(
      _profile(
        ServiceKind.image,
        address: 'https://test.example/relay/v1/chat/completions',
      ).endpoint.path,
      '/relay/v1/images/generations',
    );
    for (final invalid in [
      'http://test.example',
      'https://user@server.example',
      'https://server.example?secret=a',
    ]) {
      expect(
        () => _profile(ServiceKind.mcp, address: invalid).endpoint,
        throwsA(isA<ModelEndpointException>()),
      );
    }
  });

  test('语音和工具的配置仅属于当前助手且可以全部移除', () async {
    final first = CommunityServices('test-a');
    final second = CommunityServices('test-b');
    await first.save(_profile(ServiceKind.speech));
    await first.enableBasic(true);
    expect(
      (await CommunityServices('test-a').read(ServiceKind.speech))?.voice,
      'fixture-voice',
    );
    expect(await second.read(ServiceKind.speech), isNull);
    expect(await second.basicTools, isFalse);
    await first.clear();
    expect(await first.basicTools, isFalse);
    expect(await first.read(ServiceKind.speech), isNull);
  });

  test('语音合成只提交选中文本，转写使用 WAV 文件并读回文字', () async {
    final adapter = _Adapter([
      ascii.encode('ID3-audio'),
      utf8.encode('{"text":"  你好  "}'),
      utf8.encode('{"error":"invalid"}'),
    ]);
    final media = CommunityMedia(dio: Dio()..httpClientAdapter = adapter);
    addTearDown(media.close);
    final root = await Directory.systemTemp.createTemp('speech-');
    addTearDown(() => root.delete(recursive: true));
    final file = await File(
      '${root.path}/local.wav',
    ).writeAsBytes(Uint8List(7000));
    final audio = await media.speech(
      _profile(ServiceKind.speech),
      '当前回复',
      CancelToken(),
    );
    expect(ascii.decode(audio), 'ID3-audio');
    final text = await media.transcribe(
      _profile(ServiceKind.transcript),
      file,
      CancelToken(),
    );
    expect(text, '你好');
    expect(adapter.requests.map((r) => r.uri.path), [
      '/v1/audio/speech',
      '/v1/audio/transcriptions',
    ]);
    expect(jsonDecode(adapter.bodies.first), {
      'model': 'fixture-model',
      'voice': 'fixture-voice',
      'input': '当前回复',
      'response_format': 'mp3',
    });
    expect(adapter.bodies.last, contains('voice.wav'));
    expect(adapter.bodies.last, isNot(contains(root.path)));
    expect(adapter.requests.every((r) => !r.followRedirects), isTrue);
    await expectLater(
      media.speech(_profile(ServiceKind.speech), '无效', CancelToken()),
      throwsA(isA<MediaFailure>()),
    );
  });

  test('生图下载需明确许可，下载请求不带服务密钥', () async {
    final response = utf8.encode(
      '{"data":[{"url":"https://cdn.example/a.png"}]}',
    );
    final adapter = _Adapter([
      response,
      response,
      [1, 2, 3],
    ]);
    final media = CommunityMedia(dio: Dio()..httpClientAdapter = adapter);
    addTearDown(media.close);
    final config = _profile(ServiceKind.image);
    await expectLater(
      media.generate(
        config,
        '猫',
        '',
        CancelToken(),
        approveDownload: (_) async => false,
      ),
      throwsA(isA<MediaFailure>()),
    );
    expect(adapter.requests, hasLength(1));
    await media.generate(
      config,
      '猫',
      '1024x1024',
      CancelToken(),
      approveDownload: (host) async => host == 'cdn.example',
    );
    expect(adapter.requests[1].headers['Authorization'], 'Bearer $_key');
    expect(adapter.requests[2].headers.containsKey('Authorization'), isFalse);
    expect(adapter.requests[2].method, 'GET');
    expect(jsonDecode(adapter.bodies[1])['size'], '1024x1024');
  });

  test('生图在解码校验后随消息保存，重开可读，删除或损坏的数据不显示', () async {
    final f = await _setup();
    const png =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';
    final adapter = _Adapter([utf8.encode('{"data":[{"b64_json":"$png"}]}')]);
    final media = CommunityMedia(dio: Dio()..httpClientAdapter = adapter);
    addTearDown(media.close);
    final bytes = await media.generate(
      _profile(ServiceKind.image),
      '小图',
      '',
      CancelToken(),
      approveDownload: (_) async => false,
    );
    await saveGeneratedImage(
      f.core.messages,
      f.id,
      '小图',
      bytes,
      CancelToken(),
      temporaryRoot: f.root,
    );
    await f.core.database.close();
    final message = (await f.core.messages.getMessages(f.id)).single;
    expect(message.role, MessageRole.user);
    final attachment = message.attachments.single;
    final file = await readGeneratedImage(
      f.core.database,
      message.id,
      attachment.id,
    );
    expect(await file!.readAsBytes(), bytes);
    expect(message.content, isNot(contains(png)));
    await f.core.messages.deleteMessage(message.id);
    expect(
      await readGeneratedImage(f.core.database, message.id, attachment.id),
      isNull,
    );
    await saveGeneratedImage(
      f.core.messages,
      f.id,
      '已经取消',
      bytes,
      CancelToken()..cancel(),
      temporaryRoot: f.root,
    );
    expect(await f.core.messages.getMessages(f.id), isEmpty);
    await expectLater(
      saveGeneratedImage(
        f.core.messages,
        f.id,
        '坏图',
        Uint8List(30),
        CancelToken(),
        temporaryRoot: f.root,
      ),
      throwsA(isA<MediaFailure>()),
    );
    expect(await f.core.messages.getMessages(f.id), isEmpty);
  });

  test('基础工具仅搜索已授权的当前单聊，回执进入下一轮', () async {
    final adapter = _Adapter([
      _stream({
        'tool_calls': [
          {
            'index': 0,
            'id': 'call-1',
            'type': 'function',
            'function': {
              'name': 'search_chat_history',
              'arguments': '{"query":"早上"}',
            },
          },
        ],
      }, 'tool_calls'),
      _stream({'content': '查到了'}, 'stop'),
    ]);
    final f = await _setup(Dio()..httpClientAdapter = adapter);
    final services = CommunityServices(f.assistant.id);
    await services.enableBasic(true);
    final second = await f.core.assistants.createAssistant(name: '另一个助手');
    final other = await f.core.conversations.createConversation(
      '隔离对话',
      assistantId: second.id,
    );
    await f.core.messages.saveMessage(other.id, 'user', '早上不应读取');
    await f.core.messages.saveMessage(f.id, 'user', '早上去上课');
    final removed = await f.core.messages.saveMessage(f.id, 'user', '早上删除内容');
    await f.core.messages.deleteMessage(removed.id);
    final token = CancelToken();
    int prompts = 0;
    final tools = CommunityTools(
      services: services,
      repository: f.core.repository,
      conversationId: f.id,
      cancel: token,
      approve: (name, destination, args) async {
        prompts++;
        return true;
      },
    );
    await f.core
        .chatWithTools(tools)
        .send(
          conversationId: f.id,
          content: '帮我回忆',
          userAlreadyPersisted: false,
          cancelToken: token,
          onDelta: (_) {},
          onDone: ({String? error}) {
            if (error != null) fail(error);
          },
        );
    expect(prompts, 1);
    expect(adapter.requests, hasLength(2));
    final payload = adapter.requests.last.data as Map;
    final result = (payload['messages'] as List).last;
    expect(result['role'], 'tool');
    expect(result['content'], contains('早上去上课'));
    expect(result['content'], isNot(contains('不应读取')));
    expect(result['content'], isNot(contains('删除内容')));
    expect((await f.core.messages.getMessages(f.id)).last.content, '查到了');
  });

  for (final (allow, multi) in [
    (false, false),
    (true, false),
    (false, true),
    (true, true),
  ]) {
    test('自配 MCP 按地址和本次确认分发同名工具 allow=$allow multi=$multi', () async {
      final methods = <String>[];
      http.Client client() => MockClient((request) async {
        if (request.url.host == 'second.example') {
          expect(request.headers['X-API-Key'], 'secret-second');
          expect(request.headers['Authorization'], isNull);
        } else {
          expect(request.headers['Authorization'], 'Bearer $_key');
        }
        expect(request.followRedirects, isFalse);
        if (request.method == 'DELETE') return http.Response('', 204);
        final body = jsonDecode(request.body) as Map;
        final method = body['method'] as String;
        methods.add(method);
        if (method == 'tools/call') {
          expect(
            request.url.host,
            multi ? 'second.example' : 'service.example',
          );
        }
        if (method == 'notifications/initialized') {
          return http.Response('', 202);
        }
        final result = switch (method) {
          'initialize' => {
            'protocolVersion': '2025-06-18',
            'capabilities': {'tools': {}},
            'serverInfo': {'name': 'fixture', 'version': '1.0'},
          },
          'tools/list' => {
            'tools': [
              {
                'name': 'lookup',
                'description': '查询',
                'inputSchema': {'type': 'object', 'properties': {}},
              },
              {'name': 'not_selected'},
              {'name': 'unsafe', 'description': _key},
            ],
          },
          'tools/call' => {
            'content': [
              {'type': 'text', 'text': '工具结果'},
            ],
          },
          _ => throw StateError(method),
        };
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({'jsonrpc': '2.0', 'id': body['id'], 'result': result}),
          ),
          200,
          headers: {
            'content-type': 'application/json',
            'mcp-session-id': 'fixture-session',
          },
        );
      });
      final cancel = CancelToken();
      final list = await CommunityMcp(
        _profile(ServiceKind.mcp),
        clientFactory: client,
      ).discover(cancel);
      expect(list.map((t) => t.name), ['lookup', 'not_selected']);
      final adapter = _Adapter([
        _stream({
          'tool_calls': [
            {
              'index': 0,
              'id': 'call-2',
              'type': 'function',
              'function': {
                'name': multi ? 'mcp_1' : 'mcp_0',
                'arguments': '{}',
              },
            },
          ],
        }, 'tool_calls'),
        _stream({'content': '完成'}, 'stop'),
      ]);
      final f = await _setup(Dio()..httpClientAdapter = adapter);
      final store = CommunityServices(f.assistant.id);
      await store.save(_profile(ServiceKind.mcp, tools: [list.first]));
      if (multi) {
        await store.save(
          ServiceProfile(
            kind: ServiceKind.mcp,
            address: 'https://second.example/mcp',
            extraHeaders: const {'X-API-Key': 'secret-second'},
            tools: [list.first],
          ),
        );
      }
      final prompts = <String>[];
      final runtime = CommunityTools(
        services: store,
        repository: f.core.repository,
        conversationId: f.id,
        cancel: cancel,
        clientFactory: client,
        approve: (name, destination, args) async {
          prompts.add(name);
          expect(
            Uri.parse(destination).host,
            multi ? 'second.example' : 'service.example',
          );
          return allow;
        },
      );
      await f.core
          .chatWithTools(runtime)
          .send(
            conversationId: f.id,
            content: '请查询',
            userAlreadyPersisted: false,
            cancelToken: cancel,
            onDelta: (_) {},
            onDone: ({String? error}) {
              if (error != null) fail(error);
            },
          );
      expect(
        runtime.resolveToolId('not_selected', {
          'not_selected': 'mcp.not_selected',
        }),
        isEmpty,
      );
      expect(prompts, ['lookup']);
      expect(
        methods.where((item) => item == 'tools/call').length,
        allow ? 1 : 0,
      );
      expect(adapter.bodies.join(), isNot(contains(_key)));
      expect(adapter.bodies.join(), isNot(contains('secret-second')));
      expect(adapter.bodies.first, isNot(contains('not_selected')));
      expect(adapter.bodies.last, contains(allow ? '工具结果' : 'CANCELLED'));
    });
  }

  testWidgets('当前助手的转写设置可编辑，修改服务地址时旧密钥清空', (tester) async {
    final assistant = Assistant.fromJson({
      'id': 'editor',
      'name': '测试',
      'created_at': DateTime.now().toIso8601String(),
      'updated_at': DateTime.now().toIso8601String(),
    });
    final store = CommunityServices(assistant.id);
    addTearDown(store.clear);
    await store.save(_profile(ServiceKind.transcript));
    await tester.pumpWidget(
      MaterialApp(home: CommunityServicePage(assistant: assistant)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('语音输入转写'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    expect(tester.widget<TextField>(fields.at(1)).obscureText, isTrue);
    await tester.enterText(fields.first, 'https://another.example/v1');
    await tester.pump();
    expect(tester.widget<TextField>(fields.at(1)).controller!.text, isEmpty);
    await tester.enterText(fields.at(1), 'new-fixture');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect((await store.read(ServiceKind.transcript))?.key, 'new-fixture');
  });
}
