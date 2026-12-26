/// MCP Client - MCP 客户端会话层
///
/// 在协议层（mcp_protocol）与传输层（mcp_transport）之上，提供完整的
/// MCP 客户端会话管理：
/// - connect/disconnect 生命周期（disconnected → connecting → ready）
/// - initialize 握手：协议版本协商 + 能力交换 + 实现信息交换
/// - initialized 通知（握手收尾，规范强制）
/// - 请求 ID 分配与统一请求封装
/// - tools / resources / prompts 全套方法（含分页游标自动翻页）
/// - ping 心跳
/// - 服务端通知分发（tools/list_changed 等）
/// - availability 状态（供上层 UI 与 Tool Runtime 使用）
library;

import 'dart:async';

import 'package:http/http.dart' as http;

import 'mcp_protocol.dart';
import 'mcp_transport.dart';

part 'mcp_client_models.dart';

/// MCP 客户端
///
/// 管理单个 MCP 服务端连接的完整生命周期与全部客户端操作。
///
/// 用法：
/// ```dart
/// final client = MCPClient(
///   config: MCPTransportConfig(endpoint: 'http://nas.local/mcp'),
/// );
/// final result = await client.connect();
/// if (result.success) {
///   final tools = await client.listAllTools();
/// }
/// ```
class MCPClient {
  /// 传输层
  final StreamableHTTPTransport _transport;

  /// 客户端实现信息
  final Implementation clientInfo;

  /// 客户端能力（首版为空）
  final ClientCapabilities capabilities;

  /// 当前状态
  MCPClientState _state = MCPClientState.disconnected;

  /// 最近一次错误（供 availability 展示）
  String? _lastError;

  /// 请求 ID 计数器
  int _nextRequestId = 1;

  /// 服务端能力（握手后）
  ServerCapabilities? _serverCapabilities;

  /// 服务端实现信息（握手后）
  Implementation? _serverInfo;

  /// 协商后的协议版本
  String? _negotiatedVersion;

  /// 通知监听器
  final List<void Function(JsonRpcNotification notification)>
  _notificationListeners = [];

  MCPClient({
    http.Client? httpClient,
    required MCPTransportConfig config,
    Implementation? clientInfo,
    ClientCapabilities? capabilities,
  }) : _transport = StreamableHTTPTransport(client: httpClient, config: config),
       clientInfo =
           clientInfo ??
           const Implementation(name: 'Azruiyoi', version: '1.0.0'),
       capabilities = capabilities ?? const ClientCapabilities();

  /// 当前状态
  MCPClientState get state => _state;

  /// 是否就绪
  bool get isReady => _state == MCPClientState.ready;

  /// 最近错误信息
  String? get lastError => _lastError;

  /// 服务端能力（未连接时为 null）
  ServerCapabilities? get serverCapabilities => _serverCapabilities;

  /// 服务端实现信息
  Implementation? get serverInfo => _serverInfo;

  /// 协商后的协议版本
  String? get negotiatedVersion => _negotiatedVersion;

  /// 会话 ID
  String? get sessionId => _transport.sessionId;

  /// 端点地址
  String get endpoint => _transport.config.endpoint;

  // ==================== 生命周期 ====================

  /// 连接并完成 initialize 握手
  ///
  /// 流程（MCP 规范 lifecycle）：
  /// 1. 发送 initialize 请求（协议版本 + 客户端能力 + 客户端信息）
  /// 2. 校验服务端返回的协议版本（协商）
  /// 3. 记录服务端能力与实现信息
  /// 4. 发送 notifications/initialized 通知
  Future<MCPConnectResult> connect() async {
    if (_state == MCPClientState.ready) {
      return MCPConnectResult.success(
        protocolVersion: _negotiatedVersion ?? MCPProtocolVersion.latest,
        serverInfo: _serverInfo ?? const Implementation(name: '', version: ''),
      );
    }

    _state = MCPClientState.connecting;
    _lastError = null;

    // 1. initialize 请求
    final params = InitializeParams(
      protocolVersion: MCPProtocolVersion.latest,
      capabilities: capabilities,
      clientInfo: clientInfo,
    );

    final JsonRpcMessage response;
    try {
      response = await _transport.sendRequest(
        JsonRpcRequest(
          id: _nextId(),
          method: MCPMethod.initialize,
          params: params.toJson(),
        ),
      );
    } on MCPTransportException catch (e) {
      _state = MCPClientState.disconnected;
      _lastError = e.message;
      return MCPConnectResult.error(
        errorCode: MCPClientErrorCode.handshakeFailed,
        errorMessage: e.message,
      );
    }

    if (response is JsonRpcErrorResponse) {
      _state = MCPClientState.disconnected;
      _lastError = '${response.error.code}: ${response.error.message}';
      return MCPConnectResult.error(
        errorCode: MCPClientErrorCode.handshakeFailed,
        errorMessage: '服务端拒绝握手: ${response.error.message}',
      );
    }

    if (response is! JsonRpcResponse) {
      _state = MCPClientState.disconnected;
      _lastError = '握手响应格式错误';
      return MCPConnectResult.error(
        errorCode: MCPClientErrorCode.handshakeFailed,
        errorMessage: '握手响应格式错误',
      );
    }

    // 2. 解析并协商协议版本
    final initResult = InitializeResult.fromJson(response.resultAsMap());
    final negotiated = MCPProtocolVersion.negotiate(
      clientVersion: MCPProtocolVersion.latest,
      serverVersion: initResult.protocolVersion,
    );

    if (negotiated == null) {
      _state = MCPClientState.disconnected;
      _lastError = '协议版本不兼容: ${initResult.protocolVersion}';
      await _transport.close();
      return MCPConnectResult.error(
        errorCode: MCPClientErrorCode.versionIncompatible,
        errorMessage: '协议版本不兼容: ${initResult.protocolVersion}',
      );
    }

    // 3. 记录服务端信息
    _negotiatedVersion = negotiated;
    _transport.protocolVersion = negotiated;
    _serverCapabilities = initResult.capabilities;
    _serverInfo = initResult.serverInfo;

    // 4. initialized 通知（规范强制，握手收尾）
    try {
      await _transport.sendNotification(
        JsonRpcNotification(method: MCPMethod.initialized),
      );
    } on MCPTransportException catch (e) {
      _state = MCPClientState.disconnected;
      _lastError = e.message;
      return MCPConnectResult.error(
        errorCode: MCPClientErrorCode.handshakeFailed,
        errorMessage: 'initialized 通知发送失败: ${e.message}',
      );
    }

    _state = MCPClientState.ready;
    return MCPConnectResult.success(
      protocolVersion: negotiated,
      serverInfo: initResult.serverInfo,
    );
  }

  /// 断开连接
  Future<void> disconnect() async {
    await _transport.close();
    _state = MCPClientState.disconnected;
    _serverCapabilities = null;
    _serverInfo = null;
    _negotiatedVersion = null;
  }

  /// 释放资源
  void dispose() {
    _notificationListeners.clear();
    _transport.dispose();
  }

  // ==================== 通知订阅 ====================

  /// 订阅服务端通知，返回取消订阅函数
  void Function() onNotification(
    void Function(JsonRpcNotification notification) listener,
  ) {
    _notificationListeners.add(listener);
    return () => _notificationListeners.remove(listener);
  }

  // ==================== 通用请求 ====================

  /// ping 心跳
  ///
  /// 成功返回 true，失败返回 false。
  Future<bool> ping() async {
    try {
      await _request(MCPMethod.ping);
      return true;
    } catch (_) {
      return false;
    }
  }

  // ==================== 工具 ====================

  /// 列出工具（单页）
  ///
  /// 返回 (工具列表, 下一页游标)。
  Future<(List<MCPToolSpec>, String?)> listTools({
    String? cursor,
    MCPCancellationToken? cancellation,
  }) async {
    final result = await _request(MCPMethod.toolsList, {
      if (cursor != null) 'cursor': cursor,
    }, cancellation);

    _validatePage(result, 'tools', 'name');
    final tools = (result['tools'] as List)
        .map((e) => MCPToolSpec.fromJson(e as Map<String, dynamic>))
        .toList();
    return (tools, result['nextCursor'] as String?);
  }

  /// 列出全部工具（自动翻页，带上限保护）
  Future<List<MCPToolSpec>> listAllTools({
    int maxPages = 50,
    int maxItems = 10000,
    int timeoutMs = 120000,
    MCPCancellationToken? cancellation,
  }) async => (await listToolsCatalog(
    maxPages: maxPages,
    maxItems: maxItems,
    timeoutMs: timeoutMs,
    cancellation: cancellation,
  )).requireComplete();

  Future<MCPListResult<MCPToolSpec>> listToolsCatalog({
    int maxPages = 50,
    int maxItems = 10000,
    int timeoutMs = 120000,
    MCPCancellationToken? cancellation,
  }) => _collectPages<MCPToolSpec>(
    (cursor, token) => listTools(cursor: cursor, cancellation: token),
    maxPages: maxPages,
    maxItems: maxItems,
    timeoutMs: timeoutMs,
    cancellation: cancellation,
  );

  /// 调用工具
  Future<MCPToolCallResult> callTool(
    String name, {
    Map<String, dynamic> arguments = const {},
    MCPCancellationToken? cancellation,
  }) async {
    final result = await _request(MCPMethod.toolsCall, {
      'name': name,
      'arguments': arguments,
    }, cancellation);
    return MCPToolCallResult.fromJson(result);
  }

  // ==================== 资源 ====================

  /// 列出资源（单页）
  Future<(List<MCPResourceSpec>, String?)> listResources({
    String? cursor,
    MCPCancellationToken? cancellation,
  }) async {
    final result = await _request(MCPMethod.resourcesList, {
      if (cursor != null) 'cursor': cursor,
    }, cancellation);

    _validatePage(result, 'resources', 'uri');
    final resources = (result['resources'] as List)
        .map((e) => MCPResourceSpec.fromJson(e as Map<String, dynamic>))
        .toList();
    return (resources, result['nextCursor'] as String?);
  }

  /// 列出全部资源（自动翻页）
  Future<List<MCPResourceSpec>> listAllResources({
    int maxPages = 50,
    int maxItems = 10000,
    int timeoutMs = 120000,
    MCPCancellationToken? cancellation,
  }) async => (await listResourcesCatalog(
    maxPages: maxPages,
    maxItems: maxItems,
    timeoutMs: timeoutMs,
    cancellation: cancellation,
  )).requireComplete();

  Future<MCPListResult<MCPResourceSpec>> listResourcesCatalog({
    int maxPages = 50,
    int maxItems = 10000,
    int timeoutMs = 120000,
    MCPCancellationToken? cancellation,
  }) => _collectPages<MCPResourceSpec>(
    (cursor, token) => listResources(cursor: cursor, cancellation: token),
    maxPages: maxPages,
    maxItems: maxItems,
    timeoutMs: timeoutMs,
    cancellation: cancellation,
  );

  /// 读取资源
  ///
  /// 返回 contents 数组（原样结构）。
  Future<List<Map<String, dynamic>>> readResource(String uri) async {
    final result = await _request(MCPMethod.resourcesRead, {'uri': uri});
    return (result['contents'] as List? ?? [])
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
  }

  /// 列出资源模板（单页）
  Future<(List<MCPResourceTemplateSpec>, String?)> listResourceTemplates({
    String? cursor,
  }) async {
    final result = await _request(MCPMethod.resourcesTemplatesList, {
      if (cursor != null) 'cursor': cursor,
    });

    final templates = (result['resourceTemplates'] as List? ?? [])
        .map((e) => MCPResourceTemplateSpec.fromJson(e as Map<String, dynamic>))
        .toList();
    return (templates, result['nextCursor'] as String?);
  }

  /// 订阅资源更新通知
  Future<void> subscribeResource(String uri) async {
    await _request(MCPMethod.resourcesSubscribe, {'uri': uri});
  }

  /// 取消订阅资源更新通知
  Future<void> unsubscribeResource(String uri) async {
    await _request(MCPMethod.resourcesUnsubscribe, {'uri': uri});
  }

  // ==================== 提示模板 ====================

  /// 列出提示模板（单页）
  Future<(List<MCPPromptSpec>, String?)> listPrompts({
    String? cursor,
    MCPCancellationToken? cancellation,
  }) async {
    final result = await _request(MCPMethod.promptsList, {
      if (cursor != null) 'cursor': cursor,
    }, cancellation);

    _validatePage(result, 'prompts', 'name');
    final prompts = (result['prompts'] as List)
        .map((e) => MCPPromptSpec.fromJson(e as Map<String, dynamic>))
        .toList();
    return (prompts, result['nextCursor'] as String?);
  }

  /// 列出全部提示模板（自动翻页）
  Future<List<MCPPromptSpec>> listAllPrompts({
    int maxPages = 50,
    int maxItems = 10000,
    int timeoutMs = 120000,
    MCPCancellationToken? cancellation,
  }) async => (await listPromptsCatalog(
    maxPages: maxPages,
    maxItems: maxItems,
    timeoutMs: timeoutMs,
    cancellation: cancellation,
  )).requireComplete();

  Future<MCPListResult<MCPPromptSpec>> listPromptsCatalog({
    int maxPages = 50,
    int maxItems = 10000,
    int timeoutMs = 120000,
    MCPCancellationToken? cancellation,
  }) => _collectPages<MCPPromptSpec>(
    (cursor, token) => listPrompts(cursor: cursor, cancellation: token),
    maxPages: maxPages,
    maxItems: maxItems,
    timeoutMs: timeoutMs,
    cancellation: cancellation,
  );

  /// 获取提示模板内容
  ///
  /// 返回原始 result（含 description / messages）。
  Future<Map<String, dynamic>> getPrompt(
    String name, {
    Map<String, dynamic> arguments = const {},
  }) async {
    return await _request(MCPMethod.promptsGet, {
      'name': name,
      'arguments': arguments,
    });
  }

  // ==================== 私有实现 ====================

  void _validatePage(Map<String, dynamic> result, String key, String identity) {
    final items = result[key];
    final cursor = result['nextCursor'];
    if (items is! List ||
        (cursor != null && cursor is! String) ||
        items.any(
          (item) =>
              item is! Map<String, dynamic> ||
              item[identity] is! String ||
              (item[identity] as String).isEmpty,
        )) {
      throw const MCPClientException(
        code: MCPClientErrorCode.malformedResult,
        message: 'MCP 分页内容或游标格式错误',
      );
    }
  }

  Future<MCPListResult<T>> _collectPages<T>(
    Future<(List<T>, String?)> Function(String?, MCPCancellationToken) fetch, {
    required int maxPages,
    required int maxItems,
    required int timeoutMs,
    MCPCancellationToken? cancellation,
  }) async {
    if (maxPages <= 0 || maxItems <= 0 || timeoutMs <= 0) {
      throw ArgumentError('MCP 分页预算必须大于零');
    }
    final token = MCPCancellationToken();
    final unsubscribe = cancellation?.listen(token.cancel);
    var timedOut = false;
    final timer = Timer(Duration(milliseconds: timeoutMs), () {
      timedOut = true;
      token.cancel();
    });
    final all = <T>[];
    final seen = <String>{};
    String? cursor;
    var pages = 0;
    MCPListResult<T> partial(String reason) => MCPListResult<T>(
      items: all,
      complete: false,
      pages: pages,
      nextCursor: cursor,
      failure: reason,
    );
    try {
      while (pages < maxPages) {
        if (token.isCancelled) {
          return partial(_paginationCancellationFailure(timedOut));
        }
        final (items, next) = await fetch(cursor, token);
        if (token.isCancelled) {
          return partial(_paginationCancellationFailure(timedOut));
        }
        pages++;
        // 即使尾页也不能超出总条目预算并假称完整。
        if (all.length + items.length > maxItems) {
          return partial('itemLimit');
        }
        all.addAll(items);
        cursor = next;
        if (next == null || next.isEmpty) {
          return MCPListResult<T>(items: all, complete: true, pages: pages);
        }
        if (!seen.add(next)) return partial('cursorCycle');
        if (all.length >= maxItems) return partial('itemLimit');
      }
      return partial('pageLimit');
    } on MCPClientException catch (error) {
      return partial(
        token.isCancelled
            ? (_paginationCancellationFailure(timedOut))
            : error.code,
      );
    } on FormatException {
      return partial(MCPClientErrorCode.malformedResult);
    } on TypeError {
      return partial(MCPClientErrorCode.malformedResult);
    } finally {
      timer.cancel();
      unsubscribe?.call();
    }
  }

  String _paginationCancellationFailure(bool timedOut) =>
      timedOut ? 'timeout' : 'cancelled';

  /// 分配请求 ID
  int _nextId() => _nextRequestId++;

  /// 统一请求封装
  ///
  /// 失败抛出 [MCPClientException]。
  Future<Map<String, dynamic>> _request(
    String method, [
    Map<String, dynamic>? params,
    MCPCancellationToken? cancellation,
  ]) async {
    if (_state != MCPClientState.ready) {
      throw const MCPClientException(
        code: MCPClientErrorCode.notConnected,
        message: 'MCP 客户端未连接',
      );
    }

    final JsonRpcMessage response;
    try {
      response = await _transport.sendRequest(
        JsonRpcRequest(id: _nextId(), method: method, params: params),
        onMessage: _dispatchServerMessage,
        cancellation: cancellation,
      );
    } on MCPTransportException catch (e) {
      _handleTransportFailure(e);
      throw MCPClientException(code: e.code, message: e.message);
    }

    if (response is JsonRpcErrorResponse) {
      throw MCPClientException(
        code: MCPClientErrorCode.rpcError,
        message: response.error.message,
        rpcErrorCode: response.error.code,
      );
    }

    if (response is JsonRpcResponse) {
      final result = response.result;
      if (result == null) {
        return {};
      }
      if (result is Map<String, dynamic>) {
        return result;
      }
      return {'result': result};
    }

    throw const MCPClientException(
      code: MCPClientErrorCode.malformedResult,
      message: '响应格式错误',
    );
  }

  /// 分发服务端消息（通知）
  void _dispatchServerMessage(JsonRpcMessage message) {
    if (message is JsonRpcNotification) {
      for (final listener in List.of(_notificationListeners)) {
        listener(message);
      }
    }
    // 服务端请求（sampling/elicitation 等）首版不支持，忽略
  }

  /// 处理传输失败：会话失效时回落到未连接状态
  void _handleTransportFailure(MCPTransportException e) {
    _lastError = e.message;
    if (e.code == MCPTransportErrorCode.sessionExpired ||
        e.code == MCPTransportErrorCode.networkError) {
      _state = MCPClientState.disconnected;
    }
  }
}
