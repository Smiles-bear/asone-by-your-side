/// MCP Transport - Streamable HTTP 传输层
///
/// 实现 MCP Streamable HTTP 传输（MCP 规范 2025-03-26 起），纯 Dart 实现：
/// - 单一 HTTP 端点，POST 发送 JSON-RPC 消息
/// - 响应支持两种形态：
///   - application/json：单个 JSON-RPC 响应
///   - text/event-stream：SSE 流，每个事件携带一条 JSON-RPC 消息
/// - 会话管理：Mcp-Session-Id 请求头（initialize 响应中由服务端下发）
/// - 协议版本头：Mcp-Protocol-Version（协商成功后随后续请求发送）
/// - SSE 解析为纯 Dart 实现，不引入新依赖
///
/// 移动端首版不做 stdio 子进程传输（底座方案 §30），
/// 也不做 GET 独立 SSE 流（首版无 sampling/elicitation 服务端主动请求场景）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'mcp_protocol.dart';

// ============================================================
// 传输配置与异常
// ============================================================

/// 传输配置
class MCPTransportConfig {
  /// 服务端点 URL（Streamable HTTP 单端点）
  final String endpoint;

  /// 总期限（毫秒，包含排队、响应头和响应体）
  final int timeoutMs;

  /// 有效进展的空闲期限；默认沿用请求期限。
  final int? idleTimeoutMs;
  final int maxBodyBytes;
  final int maxSseEvents;

  /// 附加请求头（如认证头，由上层注入）
  final Map<String, String> extraHeaders;

  const MCPTransportConfig({
    required this.endpoint,
    this.timeoutMs = 30000,
    this.idleTimeoutMs,
    this.maxBodyBytes = 32 * 1024 * 1024,
    this.maxSseEvents = 10000,
    this.extraHeaders = const {},
  });

  /// 复制并修改
  MCPTransportConfig copyWith({
    String? endpoint,
    int? timeoutMs,
    int? idleTimeoutMs,
    int? maxBodyBytes,
    int? maxSseEvents,
    Map<String, String>? extraHeaders,
  }) {
    return MCPTransportConfig(
      endpoint: endpoint ?? this.endpoint,
      timeoutMs: timeoutMs ?? this.timeoutMs,
      idleTimeoutMs: idleTimeoutMs ?? this.idleTimeoutMs,
      maxBodyBytes: maxBodyBytes ?? this.maxBodyBytes,
      maxSseEvents: maxSseEvents ?? this.maxSseEvents,
      extraHeaders: extraHeaders ?? this.extraHeaders,
    );
  }

  /// 从 JSON 对象创建（extraHeaders 不含敏感值，敏感值走 SecretStore）
  factory MCPTransportConfig.fromJson(Map<String, dynamic> json) {
    return MCPTransportConfig(
      endpoint: json['endpoint'] as String,
      timeoutMs: json['timeoutMs'] as int? ?? 30000,
      idleTimeoutMs: json['idleTimeoutMs'] as int?,
      maxBodyBytes: json['maxBodyBytes'] as int? ?? 32 * 1024 * 1024,
      maxSseEvents: json['maxSseEvents'] as int? ?? 10000,
      extraHeaders:
          (json['extraHeaders'] as Map?)?.map(
            (k, v) => MapEntry(k as String, v as String),
          ) ??
          {},
    );
  }

  /// 转换为 JSON 对象
  Map<String, dynamic> toJson() {
    return {
      'endpoint': endpoint,
      'timeoutMs': timeoutMs,
      if (idleTimeoutMs != null) 'idleTimeoutMs': idleTimeoutMs,
      'maxBodyBytes': maxBodyBytes,
      'maxSseEvents': maxSseEvents,
      if (extraHeaders.isNotEmpty) 'extraHeaders': extraHeaders,
    };
  }
}

/// 传输错误码
class MCPTransportErrorCode {
  /// HTTP 层错误（非 200/202）
  static const String httpError = 'TRANSPORT_HTTP_ERROR';

  /// 请求超时
  static const String timeout = 'TRANSPORT_TIMEOUT';

  /// 会话失效（404 且携带了会话头）
  static const String sessionExpired = 'TRANSPORT_SESSION_EXPIRED';

  /// 响应无法解析
  static const String invalidResponse = 'TRANSPORT_INVALID_RESPONSE';

  /// 网络连接失败
  static const String networkError = 'TRANSPORT_NETWORK_ERROR';

  static const String resourceLimit = 'TRANSPORT_RESOURCE_LIMIT';
  static const String cancelled = 'TRANSPORT_CANCELLED';

  MCPTransportErrorCode._();
}

/// 传输异常
class MCPTransportException implements Exception {
  /// 错误码（见 [MCPTransportErrorCode]）
  final String code;

  /// 错误信息
  final String message;

  /// HTTP 状态码（如适用）
  final int? statusCode;

  const MCPTransportException({
    required this.code,
    required this.message,
    this.statusCode,
  });

  @override
  String toString() => 'MCPTransportException($code: $message)';
}

// ============================================================
// SSE 解析（纯 Dart）
// ============================================================

/// SSE 事件
class SSEEvent {
  /// 事件数据（多行 data 以换行连接）
  final String data;

  const SSEEvent(this.data);

  @override
  String toString() => 'SSEEvent($data)';
}

/// SSE 解析器
///
/// 按 Server-Sent Events 规范解析文本流：
/// - 以 `:` 开头的行是注释，忽略
/// - `data:` 字段累积事件数据（多行以换行连接）
/// - 空行表示一个事件结束
/// - 其他字段（event:/id:/retry:）本实现忽略
class SSEParser {
  SSEParser._();

  /// 从文本行流解析出 SSE 事件流
  static Stream<SSEEvent> parseLines(Stream<String> lines) async* {
    final dataBuffer = StringBuffer();
    var hasData = false;

    await for (final rawLine in lines) {
      // 去掉行尾 \r（\r\n 换行的情况）
      final line = rawLine.endsWith('\r')
          ? rawLine.substring(0, rawLine.length - 1)
          : rawLine;

      if (line.isEmpty) {
        // 空行：事件边界
        if (hasData) {
          yield SSEEvent(dataBuffer.toString());
          dataBuffer.clear();
          hasData = false;
        }
        continue;
      }

      if (line.startsWith(':')) {
        // 注释行，忽略
        continue;
      }

      final colonIndex = line.indexOf(':');
      final field = colonIndex < 0 ? line : line.substring(0, colonIndex);
      var value = colonIndex < 0 ? '' : line.substring(colonIndex + 1);
      // 规范：冒号后若有一个前导空格，去掉
      if (value.startsWith(' ')) {
        value = value.substring(1);
      }

      if (field == 'data') {
        if (hasData) {
          dataBuffer.write('\n');
        }
        dataBuffer.write(value);
        hasData = true;
      }
      // 其他字段（event/id/retry）忽略
    }

    // 流结束时若有未以空行收尾的数据，也作为一个事件
    if (hasData) {
      yield SSEEvent(dataBuffer.toString());
    }
  }

  /// 将字节流转换为行流（UTF-8）
  static Stream<String> bytesToLines(Stream<List<int>> byteStream) {
    // cast 处理运行时类型为 Stream<Uint8List> 的流（utf8.encode 产物）
    return byteStream
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter());
  }
}

// ============================================================
// Streamable HTTP 传输
// ============================================================

/// Streamable HTTP 传输
///
/// 负责 MCP 客户端与服务端之间的 HTTP 消息传递与会话管理。
/// 本层不做业务语义（握手流程、工具发现等由上层 MCPClient 负责）。
class StreamableHTTPTransport {
  final http.Client _client;
  final MCPTransportConfig config;
  String? sessionId;
  String? protocolVersion;
  Future<void> _sendLock = Future.value();
  final Set<_MCPExchange> _active = {};
  bool _disposed = false;

  StreamableHTTPTransport({http.Client? client, required this.config})
    : _client = client ?? http.Client() {
    if (config.timeoutMs <= 0 ||
        (config.idleTimeoutMs ?? config.timeoutMs) <= 0 ||
        config.maxBodyBytes <= 0 ||
        config.maxSseEvents <= 0) {
      throw ArgumentError('MCP 传输预算必须大于零');
    }
  }

  Future<JsonRpcMessage> sendRequest(
    JsonRpcRequest request, {
    void Function(JsonRpcMessage message)? onMessage,
    MCPCancellationToken? cancellation,
  }) => _serialized(cancellation, (exchange) async {
    final streamed = await _sendRaw('POST', request.toJson(), exchange);
    final headerSession = streamed.headers['mcp-session-id'];
    if (headerSession != null && headerSession.isNotEmpty) {
      sessionId = headerSession;
    }
    final isSse = (streamed.headers['content-type'] ?? '').contains(
      'text/event-stream',
    );
    final bytes = exchange.bind(streamed.stream, isSse: isSse);
    if (streamed.statusCode != 200) {
      await _discardBody(bytes, isSse: isSse);
      _throwHttpError(streamed.statusCode);
    }
    if (isSse) {
      return _readSseStream(bytes, request.id, onMessage, exchange);
    }
    final message = _parseMessage(await _drainBody(bytes));
    _requireResponse(message, request.id);
    return message;
  });

  Future<void> sendNotification(
    JsonRpcNotification notification, {
    MCPCancellationToken? cancellation,
  }) => _serialized(cancellation, (exchange) async {
    final streamed = await _sendRaw('POST', notification.toJson(), exchange);
    final isSse = (streamed.headers['content-type'] ?? '').contains(
      'text/event-stream',
    );
    await _discardBody(
      exchange.bind(streamed.stream, isSse: isSse),
      isSse: isSse,
    );
    if (streamed.statusCode != 200 && streamed.statusCode != 202) {
      _throwHttpError(streamed.statusCode);
    }
  });

  Future<void> close() async {
    // 断开时先取消活跃/排队请求，DELETE 自身也受相同资源限制。
    for (final exchange in _active.toList()) {
      exchange.fail(
        const MCPTransportException(
          code: MCPTransportErrorCode.cancelled,
          message: 'MCP 会话正在关闭',
        ),
      );
    }
    if (sessionId == null) return;
    try {
      await _serialized<void>(null, (exchange) async {
        final streamed = await _sendRaw('DELETE', null, exchange);
        final isSse = (streamed.headers['content-type'] ?? '').contains(
          'text/event-stream',
        );
        await _discardBody(
          exchange.bind(streamed.stream, isSse: isSse),
          isSse: isSse,
        );
      });
    } catch (_) {
      // 服务端可不实现 DELETE。
    } finally {
      sessionId = null;
    }
  }

  void dispose() {
    _disposed = true;
    for (final exchange in _active.toList()) {
      exchange.fail(
        const MCPTransportException(
          code: MCPTransportErrorCode.cancelled,
          message: 'MCP 传输已关闭',
        ),
      );
    }
    _client.close();
  }

  Future<T> _serialized<T>(
    MCPCancellationToken? cancellation,
    Future<T> Function(_MCPExchange) action,
  ) async {
    if (_disposed) {
      throw const MCPTransportException(
        code: MCPTransportErrorCode.cancelled,
        message: 'MCP 传输已关闭',
      );
    }
    final exchange = _MCPExchange(config, cancellation);
    _active.add(exchange);
    final previous = _sendLock;
    final released = Completer<void>();
    // 排队请求取消不能让其后继越过仍在执行的前驱。
    _sendLock = previous.then((_) => released.future);
    try {
      await exchange.wait(previous);
      exchange.check();
      return await exchange.wait(action(exchange));
    } on MCPTransportException {
      rethrow;
    } on FormatException {
      throw const MCPTransportException(
        code: MCPTransportErrorCode.invalidResponse,
        message: 'MCP 响应编码或消息格式无效',
      );
    } catch (_) {
      throw const MCPTransportException(
        code: MCPTransportErrorCode.networkError,
        message: 'MCP 网络连接失败',
      );
    } finally {
      try {
        exchange.finish();
      } finally {
        _active.remove(exchange);
        released.complete();
      }
    }
  }

  Future<http.StreamedResponse> _sendRaw(
    String method,
    Map<String, dynamic>? body,
    _MCPExchange exchange,
  ) async {
    exchange.check();
    final request = http.AbortableRequest(
      method,
      Uri.parse(config.endpoint),
      abortTrigger: exchange.abortTrigger,
    );
    // 用户授权的凭据和工具参数仅可发到已配置的 MCP 端点。
    request.followRedirects = false;
    _applyHeaders(request);
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    final response = await _client.send(request);
    // 注入的不支持 abort 的客户端也不能留下迟到响应体无人释放。
    if (exchange.ended) {
      _cancelSubscription(response.stream.listen((_) {}));
      exchange.check();
    }
    exchange.progress();
    return response;
  }

  void _applyHeaders(http.Request request) {
    request.headers['Accept'] = 'application/json, text/event-stream';
    if (sessionId != null && sessionId!.isNotEmpty) {
      request.headers['Mcp-Session-Id'] = sessionId!;
    }
    if (protocolVersion != null && protocolVersion!.isNotEmpty) {
      request.headers['Mcp-Protocol-Version'] = protocolVersion!;
    }
    request.headers.addAll(config.extraHeaders);
  }

  Future<String> _drainBody(Stream<List<int>> stream) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      builder.add(chunk);
    }
    return utf8.decode(builder.takeBytes());
  }

  Future<void> _discardBody(
    Stream<List<int>> bytes, {
    bool isSse = false,
  }) async {
    if (isSse) {
      await for (final _ in _boundedSseEvents(bytes)) {}
    } else {
      await for (final _ in bytes) {}
    }
  }

  Stream<SSEEvent> _boundedSseEvents(Stream<List<int>> bytes) async* {
    var count = 0;
    final events = SSEParser.parseLines(SSEParser.bytesToLines(bytes));
    await for (final event in events) {
      if (++count > config.maxSseEvents) {
        throw const MCPTransportException(
          code: MCPTransportErrorCode.resourceLimit,
          message: 'MCP SSE 事件数超过上限',
        );
      }
      yield event;
    }
  }

  Future<JsonRpcMessage> _readSseStream(
    Stream<List<int>> bytes,
    Object requestId,
    void Function(JsonRpcMessage message)? onMessage,
    _MCPExchange exchange,
  ) async {
    await for (final event in _boundedSseEvents(bytes)) {
      final message = _parseMessage(event.data);
      if (message is JsonRpcResponse || message is JsonRpcErrorResponse) {
        _requireResponse(message, requestId);
        return message;
      }
      // 通知和服务端请求可穿插，但不能伪装成响应。
      if (message is JsonRpcNotification &&
          message.method == MCPMethod.progress) {
        exchange.progress();
      }
      onMessage?.call(message);
    }
    throw const MCPTransportException(
      code: MCPTransportErrorCode.invalidResponse,
      message: 'SSE 流结束但未收到与请求匹配的响应',
    );
  }

  JsonRpcMessage _parseMessage(String body) {
    try {
      final json = jsonDecode(body);
      if (json is! Map<String, dynamic> || json['jsonrpc'] != '2.0') {
        throw const FormatException();
      }
      if (json.containsKey('method')) {
        _validateMethodMessage(json);
      } else {
        _validateResponseMessage(json);
      }
      final message = JsonRpcMessage.parse(json);
      if (message == null) throw const FormatException();
      return message;
    } catch (_) {
      throw const MCPTransportException(
        code: MCPTransportErrorCode.invalidResponse,
        message: '响应不是有效的 JSON-RPC 2.0 消息',
      );
    }
  }

  /// Requests and notifications share method/params shape; only requests have
  /// a typed id. Result/error members are never valid on either method form.
  static void _validateMethodMessage(Map<String, dynamic> json) {
    final id = json['id'];
    if (json['method'] is! String ||
        json.containsKey('result') ||
        json.containsKey('error') ||
        (json.containsKey('id') && id is! int && id is! String) ||
        (json['params'] != null && json['params'] is! Map<String, dynamic>)) {
      throw const FormatException();
    }
  }

  /// Responses require one result or well-formed error and the original id
  /// type; the caller separately checks that id against the active exchange.
  static void _validateResponseMessage(Map<String, dynamic> json) {
    final id = json['id'];
    final hasError = json.containsKey('error');
    if ((id is! int && id is! String) ||
        json.containsKey('result') == hasError) {
      throw const FormatException();
    }
    if (hasError) {
      final error = json['error'];
      if (error is! Map<String, dynamic> ||
          error['code'] is! int ||
          error['message'] is! String) {
        throw const FormatException();
      }
    }
  }

  void _requireResponse(JsonRpcMessage message, Object requestId) {
    final id = switch (message) {
      JsonRpcResponse() => message.id,
      JsonRpcErrorResponse() => message.id,
      _ => null,
    };
    // ID 的 JSON 类型同样是身份的一部分，数字 1 不等于字符串 "1"。
    if (id == null ||
        id.runtimeType != requestId.runtimeType ||
        id != requestId) {
      throw const MCPTransportException(
        code: MCPTransportErrorCode.invalidResponse,
        message: 'MCP 响应类型或请求 ID 不匹配',
      );
    }
  }

  Never _throwHttpError(int statusCode) {
    if (statusCode == 404 && sessionId != null && sessionId!.isNotEmpty) {
      throw MCPTransportException(
        code: MCPTransportErrorCode.sessionExpired,
        message: 'MCP 会话已失效',
        statusCode: statusCode,
      );
    }
    throw MCPTransportException(
      code: MCPTransportErrorCode.httpError,
      message: 'HTTP $statusCode',
      statusCode: statusCode,
    );
  }
}

void _cancelSubscription(StreamSubscription<dynamic> subscription) {
  try {
    unawaited(subscription.cancel().catchError((Object _) {}));
  } catch (_) {
    // 清理失败不替换原始错误，也不阻止释放串行锁。
  }
}

/// 本地取消信号；不发送服务端取消通知，也不扩大 MCP 能力/授权。
class MCPCancellationToken {
  bool _cancelled = false;
  final Set<void Function()> _listeners = {};
  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in _listeners.toList()) {
      listener();
    }
    _listeners.clear();
  }

  void Function() listen(void Function() listener) {
    if (_cancelled) {
      listener();
      return () {};
    }
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }
}

/// 每次交换的独立期限和订阅。取消底层订阅时不等待外部 onCancel，
/// 避免一个不合作的流让本地请求和串行锁再次永久挂起。
class _MCPExchange {
  final MCPTransportConfig config;
  final Completer<void> _abort = Completer<void>();
  final Completer<void> _stopped = Completer<void>();
  MCPTransportException? _failure;
  Timer? _totalTimer;
  Timer? _idleTimer;
  void Function()? _unsubscribe;
  StreamSubscription<List<int>>? _subscription;
  StreamController<List<int>>? _body;
  bool ended = false;
  int _bytes = 0;

  _MCPExchange(this.config, MCPCancellationToken? cancellation) {
    _totalTimer = Timer(Duration(milliseconds: config.timeoutMs), () {
      fail(
        const MCPTransportException(
          code: MCPTransportErrorCode.timeout,
          message: 'MCP 请求总期限已到',
        ),
      );
    });
    progress();
    _unsubscribe = cancellation?.listen(() {
      fail(
        const MCPTransportException(
          code: MCPTransportErrorCode.cancelled,
          message: 'MCP 请求已取消',
        ),
      );
    });
  }

  Future<void> get abortTrigger => _abort.future;

  void check() {
    if (_failure != null) throw _failure!;
    if (ended) {
      throw const MCPTransportException(
        code: MCPTransportErrorCode.cancelled,
        message: 'MCP 请求已结束',
      );
    }
  }

  Future<T> wait<T>(Future<T> future) async {
    try {
      final value = await Future.any<T>([
        future,
        _stopped.future.then<T>((_) => throw _failure!),
      ]);
      // fail() 同时关闭 body。派生读取可能先观察到 EOF 并返回，
      // 但该 EOF 不能把已记录的超时/超限/取消改成成功。
      check();
      return value;
    } catch (_) {
      // 同样不能让 EOF 后的 JSON/SSE 格式错误覆盖清理前的根因。
      if (_failure != null) throw _failure!;
      rethrow;
    }
  }

  void progress() {
    if (ended) return;
    _idleTimer?.cancel();
    _idleTimer = Timer(
      Duration(milliseconds: config.idleTimeoutMs ?? config.timeoutMs),
      () => fail(
        const MCPTransportException(
          code: MCPTransportErrorCode.timeout,
          message: 'MCP 响应空闲期限已到',
        ),
      ),
    );
  }

  Stream<List<int>> bind(Stream<List<int>> source, {bool isSse = false}) {
    check();
    final controller = StreamController<List<int>>(sync: true);
    _body = controller;
    controller.onListen = () {
      _subscription = source.listen(
        (chunk) {
          if (ended) return;
          _bytes += chunk.length;
          if (_bytes > config.maxBodyBytes) {
            fail(
              const MCPTransportException(
                code: MCPTransportErrorCode.resourceLimit,
                message: 'MCP 响应字节数超过上限',
              ),
            );
            return;
          }
          // SSE 心跳/注释和未知事件不算有效进展。
          if (!isSse && chunk.isNotEmpty) progress();
          controller.add(chunk);
        },
        onError: controller.addError,
        onDone: controller.close,
      );
    };
    controller.onPause = () => _subscription?.pause();
    controller.onResume = () => _subscription?.resume();
    controller.onCancel = () {
      final subscription = _subscription;
      if (subscription != null) _cancelSubscription(subscription);
    };
    return controller.stream;
  }

  void fail(MCPTransportException failure) {
    if (ended) return;
    _failure = failure;
    _stopped.complete();
    finish();
  }

  void finish() {
    if (ended) return;
    ended = true;
    _totalTimer?.cancel();
    _idleTimer?.cancel();
    _unsubscribe?.call();
    if (!_abort.isCompleted) _abort.complete();
    final subscription = _subscription;
    if (subscription != null) _cancelSubscription(subscription);
    final body = _body;
    if (body != null) unawaited(body.close());
  }
}
