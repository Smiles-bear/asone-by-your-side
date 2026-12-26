import 'dart:async';
import 'dart:convert';

import 'local_core/chat/chat_engine_strategies.dart';
import 'local_core/core_repository.dart';
import 'tool_runtime/tool_executor.dart';
import 'tool_runtime/tool_result.dart';
import 'package:dio/dio.dart';
import 'package:http/http.dart' as http;

import 'community_services.dart';
import 'mcp/mcp_client.dart';
import 'mcp/mcp_transport.dart';

/// 只有用户主动刷新目录或确认单次调用时才连接，普通聊天不访问外部工具服务。
class CommunityMcp {
  CommunityMcp(this.profile, {this.clientFactory});
  final ServiceProfile profile;
  final http.Client Function()? clientFactory;

  Future<T> _connected<T>(
    CancelToken cancel,
    Future<T> Function(MCPClient) run,
  ) async {
    if (cancel.isCancelled || profile.kind != ServiceKind.mcp) {
      throw StateError('连接已取消');
    }
    final client = MCPClient(
      config: MCPTransportConfig(
        endpoint: profile.endpoint.toString(),
        extraHeaders: profile.headers,
        maxBodyBytes: 1024 * 1024,
      ),
      httpClient: clientFactory?.call(),
    );
    var active = true;
    unawaited(
      cancel.whenCancel.then((_) {
        if (active) client.dispose();
      }),
    );
    try {
      final result = await client.connect();
      if (!result.success || cancel.isCancelled) throw StateError('MCP 连接失败');
      return await run(client);
    } finally {
      if (!cancel.isCancelled && client.isReady) {
        try {
          await client.disconnect().timeout(const Duration(seconds: 2));
        } catch (_) {}
      }
      if (!cancel.isCancelled) client.dispose();
      active = false;
    }
  }

  Future<List<MCPToolSpec>> discover(CancelToken cancel) =>
      _connected(cancel, (client) async {
        final items = await client.listAllTools(
          maxPages: 12,
          maxItems: 256,
          timeoutMs: 30000,
        );
        final names = <String>{};
        return [
          for (final tool in items)
            if (RegExp(r'^[a-zA-Z0-9_.-]{1,128}$').hasMatch(tool.name) &&
                names.add(tool.name) &&
                (tool.inputSchema == null ||
                    tool.inputSchema?['type'] == 'object') &&
                !containsKeyMaterial(jsonEncode(tool.toJson())))
              tool,
        ];
      });

  bool containsKeyMaterial(String value) =>
      profile.key.isNotEmpty && value.contains(profile.key);

  Future<String> call(
    MCPToolSpec tool,
    Map<String, dynamic> arguments,
    CancelToken cancel,
  ) => _connected(cancel, (client) async {
    if (!profile.tools.any((t) => t.name == tool.name) || cancel.isCancelled) {
      throw StateError('未授权');
    }
    final result = await client.callTool(tool.name, arguments: arguments);
    if (result.isError) throw StateError('MCP 工具执行失败');
    final content = result.content
        .where((item) => item.type == 'text')
        .map((item) => item.text ?? '')
        .join('\n');
    final text = content.isNotEmpty
        ? content
        : jsonEncode(result.structuredContent ?? {});
    if (containsKeyMaterial(text)) throw StateError('返回包含凭据');
    return text;
  });
}

typedef ToolApproval =
    Future<bool> Function(String name, String destination, String arguments);

/// 每次单聊发送单独创建，仅认可该次请求实际提供的别名和用户批准的参数。
class CommunityTools implements ChatToolSchemaStrategy, ChatToolRuntime {
  CommunityTools({
    required this.services,
    required this.repository,
    required this.conversationId,
    required this.cancel,
    required this.approve,
    this.clientFactory,
  });

  final CommunityServices services;
  final CoreRepository repository;
  final String conversationId;
  final CancelToken cancel;
  final ToolApproval approve;
  final http.Client Function()? clientFactory;
  final _allowed = <String, String>{};
  final _remote = <String, MCPToolSpec>{};
  final _completed = <String>{};
  ServiceProfile? _profile;
  static const _time = 'current_time';
  static const _search = 'search_chat_history';
  static const _empty = {'type': 'object', 'properties': <String, Object?>{}};

  @override
  Future<ChatToolSchemaSetup> prepareToolSchema(
    ChatToolSchemaRequest request,
  ) async {
    _allowed.clear();
    _remote.clear();
    if (!request.toolsEnabled ||
        cancel.isCancelled ||
        request.assistantId != services.assistantId ||
        request.conversationId != conversationId) {
      return const ChatToolSchemaSetup.empty();
    }
    final tools = <Map<String, Object?>>[];
    void add(
      String alias,
      String id,
      String description,
      Map<String, Object?> parameters,
    ) {
      if (request.toolIdDenylist.contains(id) ||
          request.allowedToolIds?.contains(id) == false) {
        return;
      }
      _allowed[alias] = id;
      tools.add({
        'type': 'function',
        'function': {
          'name': alias,
          'description': description,
          'parameters': parameters,
        },
      });
    }

    try {
      if (await services.basicTools) {
        add(_time, _time, '读取用户设备的当前本地日期和时间', _empty);
        add(_search, _search, '仅搜索当前单聊中已显示的聊天记录，须经用户同意', const {
          'type': 'object',
          'properties': {
            'query': {'type': 'string'},
          },
          'required': ['query'],
        });
      }
      _profile = await services.read(ServiceKind.mcp);
      for (final item in _profile?.tools ?? const <MCPToolSpec>[]) {
        final alias = 'mcp_${_remote.length}';
        final id = 'mcp.${item.name}';
        _remote[id] = item;
        final desc = item.description;
        add(
          alias,
          id,
          '${item.name} · ${desc.length <= 500 ? desc : desc.substring(0, 500)}',
          item.inputSchema ?? _empty,
        );
      }
    } catch (_) {
      _allowed.clear();
      return const ChatToolSchemaSetup.empty();
    }
    return ChatToolSchemaSetup(
      tools: tools,
      aliasToToolId: Map.unmodifiable(_allowed),
      candidateToolIds: _allowed.values.toList(),
      excludedToolReasons: const {},
      holdVisibleReply: false,
    );
  }

  @override
  String resolveToolId(String modelName, Map<String, String> aliasToToolId) =>
      _allowed.containsKey(modelName) &&
          _allowed[modelName] == aliasToToolId[modelName]
      ? _allowed[modelName]!
      : '';

  bool _permitted(ToolCall call, ToolContext context) =>
      !cancel.isCancelled &&
      conversationId.isNotEmpty &&
      context.conversationId == conversationId &&
      context.assistantId == services.assistantId &&
      _allowed.containsValue(call.toolId) &&
      (context.metadata['allowed_tool_ids'] as List?)?.contains(call.toolId) ==
          true;

  ToolResult _denied() => ToolResult.error(
    errorCode: 'NOT_ALLOWED',
    errorMessage: '工具未授权或参数无效',
    executionTimeMs: 0,
  );

  @override
  Future<ToolResult> executeTool({
    required ToolCall call,
    required ToolContext context,
  }) async {
    if (!_permitted(call, context) ||
        _completed.length >= 8 ||
        call.callId.isEmpty ||
        !_completed.add(call.callId) ||
        jsonEncode(call.arguments).length > 8192) {
      return _denied();
    }
    if (call.toolId == _time) {
      if (call.arguments.isNotEmpty || !await services.basicTools) {
        return _denied();
      }
      final now = DateTime.now();
      return ToolResult.success(
        data: {
          'localTime': now.toIso8601String(),
          'utcOffsetMinutes': now.timeZoneOffset.inMinutes,
        },
        executionTimeMs: 1,
      );
    }
    if (call.toolId == _search) {
      final query = call.arguments['query'];
      if (call.arguments.length != 1 ||
          query is! String ||
          query.trim().isEmpty ||
          query.length > 100) {
        return _denied();
      }
    }
    return ToolResult.requireConfirmation(
      confirmationMessage: call.toolId,
      executionTimeMs: 0,
    );
  }

  @override
  Future<ToolResult> awaitUserConfirmation({
    required ToolCall call,
    required ToolContext context,
    required ToolResult initialResult,
    void Function(String requestId)? onPendingCreated,
  }) async {
    if (initialResult.status != ToolResultStatus.requireConfirmation) {
      return initialResult;
    }
    if (!_permitted(call, context)) return _denied();
    final remote = _remote[call.toolId];
    final profile = _profile;
    final clock = Stopwatch()..start();
    try {
      final allowed = await approve(
        remote?.name ?? '搜索当前对话',
        remote == null ? '仅在本机查找' : profile!.endpoint.toString(),
        const JsonEncoder.withIndent('  ').convert(call.arguments),
      );
      if (!allowed || !_permitted(call, context)) {
        return ToolResult.cancelled(executionTimeMs: clock.elapsedMilliseconds);
      }
      String text;
      if (remote == null && call.toolId == _search) {
        if (!await services.basicTools) return _denied();
        final query = (call.arguments['query'] as String).trim().toLowerCase();
        final rows = await repository.getMessages(conversationId);
        text = jsonEncode(
          rows.reversed
              .where(
                (m) =>
                    (m.role == 'user' || m.role == 'assistant') &&
                    m.content.toLowerCase().contains(query),
              )
              .take(5)
              .map(
                (m) => {
                  'role': m.role,
                  'content': m.content.length > 800
                      ? m.content.substring(0, 800)
                      : m.content,
                },
              )
              .toList(),
        );
      } else if (remote != null && profile != null) {
        final current = await services.read(ServiceKind.mcp);
        if (jsonEncode(current?.toJson()) != jsonEncode(profile.toJson())) {
          return _denied();
        }
        text = await CommunityMcp(
          profile,
          clientFactory: clientFactory,
        ).call(remote, call.arguments, cancel);
      } else {
        return _denied();
      }
      if (cancel.isCancelled) return _denied();
      return ToolResult.success(
        data: {
          'text': text.length <= 8000 ? text : '${text.substring(0, 8000)}…',
        },
        executionTimeMs: clock.elapsedMilliseconds,
      );
    } catch (_) {
      return ToolResult.error(
        errorCode: 'TOOL_FAILED',
        errorMessage: '工具未完成，请检查配置或连接',
        executionTimeMs: clock.elapsedMilliseconds,
      );
    }
  }
}
