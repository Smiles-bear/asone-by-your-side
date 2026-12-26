/// MCP Protocol - Model Context Protocol 协议层
///
/// 实现 MCP 协议的消息编解码与协议常量，是整个 MCP 底座的最底层。
/// 基于 JSON-RPC 2.0，纯 Dart 实现，不引入新依赖。
///
/// 参考规范：MCP Specification 2025-06-18 / 2025-11-25
/// https://modelcontextprotocol.io/specification
///
/// 本模块负责：
/// - JSON-RPC 2.0 消息建模（request / notification / response / error）
/// - JSON-RPC 消息解析（从原始 JSON Map 判别类型）
/// - MCP 协议版本常量与版本协商
/// - MCP 方法名常量
/// - JSON-RPC / MCP 错误码常量
/// - 客户端/服务端能力（capabilities）建模
/// - 实现信息（clientInfo / serverInfo）建模
/// - initialize 请求参数与结果建模
library;

import 'dart:convert';

// ============================================================
// 协议版本
// ============================================================

/// MCP 协议版本常量
///
/// MCP 以日期字符串作为协议版本标识。客户端在 initialize 时携带
/// 自己支持的最新版本，服务端返回它实际支持的版本，二者不一致时
/// 由调用方决定是否兼容或断开。
class MCPProtocolVersion {
  /// 2024-11-05 版本
  static const String v2024_11_05 = '2024-11-05';

  /// 2025-03-26 版本（引入 Streamable HTTP 传输）
  static const String v2025_03_26 = '2025-03-26';

  /// 2025-06-18 版本
  static const String v2025_06_18 = '2025-06-18';

  /// 2025-11-25 版本（当前稳定版）
  static const String v2025_11_25 = '2025-11-25';

  /// 客户端默认携带的最新协议版本
  static const String latest = v2025_11_25;

  /// 客户端支持的全部协议版本（从新到旧）
  static const List<String> supported = [
    v2025_11_25,
    v2025_06_18,
    v2025_03_26,
    v2024_11_05,
  ];

  MCPProtocolVersion._();

  /// 判断指定版本是否在客户端支持列表中
  static bool isSupported(String version) => supported.contains(version);

  /// 版本协商
  ///
  /// [clientVersion] 客户端携带的版本（通常是 [latest]）
  /// [serverVersion] 服务端返回的版本
  ///
  /// 返回协商后应使用的版本：
  /// - 若服务端版本受支持，返回服务端版本；
  /// - 否则返回 null，表示版本不兼容，调用方应断开连接。
  static String? negotiate({
    required String clientVersion,
    required String serverVersion,
  }) {
    if (serverVersion == clientVersion) {
      return serverVersion;
    }
    if (isSupported(serverVersion)) {
      return serverVersion;
    }
    return null;
  }
}

// ============================================================
// JSON-RPC / MCP 错误码
// ============================================================

/// JSON-RPC 与 MCP 错误码常量
class MCPErrorCode {
  // ---- JSON-RPC 2.0 标准错误码 ----

  /// 解析错误：服务端收到无效 JSON
  static const int parseError = -32700;

  /// 无效请求：发送的 JSON 不是一个有效的请求对象
  static const int invalidRequest = -32600;

  /// 方法不存在：方法不存在或不可用
  static const int methodNotFound = -32601;

  /// 无效参数：方法参数无效
  static const int invalidParams = -32602;

  /// 内部错误：JSON-RPC 内部错误
  static const int internalError = -32603;

  // ---- MCP 保留服务端错误码区间 ----

  /// 服务端错误区间下限（-32000 到 -32099 为保留的实现自定义错误）
  static const int serverErrorMin = -32099;

  /// 服务端错误区间上限
  static const int serverErrorMax = -32000;

  MCPErrorCode._();

  /// 判断给定错误码是否落在 JSON-RPC 保留的服务端错误区间
  static bool isServerError(int code) =>
      code >= serverErrorMin && code <= serverErrorMax;
}

// ============================================================
// MCP 方法名常量
// ============================================================

/// MCP 方法名常量
///
/// 覆盖生命周期、工具、资源、提示模板、ping、日志、取消与进度通知。
class MCPMethod {
  // ---- 生命周期 ----

  /// 初始化握手（客户端 → 服务端，第一个请求）
  static const String initialize = 'initialize';

  /// 初始化完成通知（客户端 → 服务端）
  static const String initialized = 'notifications/initialized';

  /// 心跳
  static const String ping = 'ping';

  // ---- 工具 ----

  /// 列出工具
  static const String toolsList = 'tools/list';

  /// 调用工具
  static const String toolsCall = 'tools/call';

  /// 工具列表变更通知（服务端 → 客户端）
  static const String toolsListChanged = 'notifications/tools/list_changed';

  // ---- 资源 ----

  /// 列出资源
  static const String resourcesList = 'resources/list';

  /// 读取资源
  static const String resourcesRead = 'resources/read';

  /// 列出资源模板
  static const String resourcesTemplatesList = 'resources/templates/list';

  /// 订阅资源更新
  static const String resourcesSubscribe = 'resources/subscribe';

  /// 取消订阅资源更新
  static const String resourcesUnsubscribe = 'resources/unsubscribe';

  /// 资源列表变更通知（服务端 → 客户端）
  static const String resourcesListChanged =
      'notifications/resources/list_changed';

  /// 资源内容更新通知（服务端 → 客户端）
  static const String resourcesUpdated = 'notifications/resources/updated';

  // ---- 提示模板 ----

  /// 列出提示模板
  static const String promptsList = 'prompts/list';

  /// 获取提示模板
  static const String promptsGet = 'prompts/get';

  /// 提示模板列表变更通知（服务端 → 客户端）
  static const String promptsListChanged = 'notifications/prompts/list_changed';

  // ---- 日志 ----

  /// 设置日志级别（客户端 → 服务端）
  static const String loggingSetLevel = 'logging/setLevel';

  /// 日志消息通知（服务端 → 客户端）
  static const String loggingMessage = 'notifications/message';

  // ---- 取消与进度 ----

  /// 取消通知（双向）
  static const String cancelled = 'notifications/cancelled';

  /// 进度通知（双向）
  static const String progress = 'notifications/progress';

  MCPMethod._();
}

// ============================================================
// JSON-RPC 2.0 消息建模
// ============================================================

/// JSON-RPC 消息类型
enum JsonRpcMessageType {
  /// 请求（有 id、有 method）
  request,

  /// 通知（无 id、有 method）
  notification,

  /// 成功响应（有 id、有 result）
  response,

  /// 错误响应（有 id、有 error）
  error,
}

/// JSON-RPC 消息基类
///
/// JSON-RPC 2.0 定义了四种消息：请求、通知、成功响应、错误响应。
/// 本基类统一携带 [jsonrpc] 版本字段（恒为 `2.0`）。
abstract class JsonRpcMessage {
  /// JSON-RPC 协议版本，恒为 `2.0`
  String get jsonrpc => '2.0';

  /// 消息类型
  JsonRpcMessageType get type;

  /// 序列化为 JSON Map
  Map<String, dynamic> toJson();

  /// 序列化为 JSON 字符串
  String encode() => jsonEncode(toJson());

  /// 从原始 JSON Map 解析为具体的消息类型
  ///
  /// 判别规则（依据 JSON-RPC 2.0 规范）：
  /// - 有 `method`：
  ///   - 有 `id` → 请求 [JsonRpcRequest]
  ///   - 无 `id` → 通知 [JsonRpcNotification]
  /// - 无 `method`（有 `id`）：
  ///   - 有 `error` → 错误响应 [JsonRpcErrorResponse]
  ///   - 否则 → 成功响应 [JsonRpcResponse]（result 可为 null）
  ///
  /// 无法判别时返回 null。
  static JsonRpcMessage? parse(Map<String, dynamic> json) {
    final method = json['method'];
    final id = json['id'];

    if (method is String) {
      if (id != null) {
        return JsonRpcRequest(
          id: id,
          method: method,
          params: json['params'] as Map<String, dynamic>?,
        );
      }
      return JsonRpcNotification(
        method: method,
        params: json['params'] as Map<String, dynamic>?,
      );
    }

    if (id != null) {
      final error = json['error'];
      if (error is Map<String, dynamic>) {
        return JsonRpcErrorResponse(
          id: id,
          error: JsonRpcError.fromJson(error),
        );
      }
      return JsonRpcResponse(id: id, result: json['result']);
    }

    return null;
  }

  /// 从 JSON 字符串解析
  ///
  /// 解析失败抛出 [FormatException]。
  static JsonRpcMessage? decode(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('JSON-RPC 消息必须是一个 JSON 对象');
    }
    return parse(decoded);
  }
}

/// JSON-RPC 请求（有 id、有 method）
class JsonRpcRequest extends JsonRpcMessage {
  /// 请求 ID（int 或 String）
  final Object id;

  /// 方法名
  final String method;

  /// 参数（可选）
  final Map<String, dynamic>? params;

  JsonRpcRequest({required this.id, required this.method, this.params});

  @override
  JsonRpcMessageType get type => JsonRpcMessageType.request;

  @override
  Map<String, dynamic> toJson() {
    return {
      'jsonrpc': jsonrpc,
      'id': id,
      'method': method,
      if (params != null) 'params': params,
    };
  }

  @override
  String toString() => 'JsonRpcRequest(id: $id, method: $method)';
}

/// JSON-RPC 通知（无 id、有 method）
class JsonRpcNotification extends JsonRpcMessage {
  /// 方法名
  final String method;

  /// 参数（可选）
  final Map<String, dynamic>? params;

  JsonRpcNotification({required this.method, this.params});

  @override
  JsonRpcMessageType get type => JsonRpcMessageType.notification;

  @override
  Map<String, dynamic> toJson() {
    return {
      'jsonrpc': jsonrpc,
      'method': method,
      if (params != null) 'params': params,
    };
  }

  @override
  String toString() => 'JsonRpcNotification(method: $method)';
}

/// JSON-RPC 成功响应（有 id、有 result）
class JsonRpcResponse extends JsonRpcMessage {
  /// 对应请求的 ID
  final Object id;

  /// 结果数据（任意 JSON 值，可为 null）
  final Object? result;

  JsonRpcResponse({required this.id, this.result});

  @override
  JsonRpcMessageType get type => JsonRpcMessageType.response;

  @override
  Map<String, dynamic> toJson() {
    return {'jsonrpc': jsonrpc, 'id': id, 'result': result};
  }

  /// result 转为 Map（若不是 Map 返回空 Map）
  Map<String, dynamic> resultAsMap() {
    final r = result;
    if (r is Map<String, dynamic>) {
      return r;
    }
    return {};
  }

  @override
  String toString() => 'JsonRpcResponse(id: $id)';
}

/// JSON-RPC 错误对象
class JsonRpcError {
  /// 错误码
  final int code;

  /// 错误信息
  final String message;

  /// 附加数据（可选）
  final Object? data;

  const JsonRpcError({required this.code, required this.message, this.data});

  factory JsonRpcError.fromJson(Map<String, dynamic> json) {
    return JsonRpcError(
      code: json['code'] as int,
      message: json['message'] as String? ?? '',
      data: json['data'],
    );
  }

  Map<String, dynamic> toJson() {
    return {'code': code, 'message': message, if (data != null) 'data': data};
  }

  @override
  String toString() => 'JsonRpcError(code: $code, message: $message)';
}

/// JSON-RPC 错误响应（有 id、有 error）
class JsonRpcErrorResponse extends JsonRpcMessage {
  /// 对应请求的 ID
  final Object id;

  /// 错误对象
  final JsonRpcError error;

  JsonRpcErrorResponse({required this.id, required this.error});

  @override
  JsonRpcMessageType get type => JsonRpcMessageType.error;

  @override
  Map<String, dynamic> toJson() {
    return {'jsonrpc': jsonrpc, 'id': id, 'error': error.toJson()};
  }

  @override
  String toString() => 'JsonRpcErrorResponse(id: $id, error: $error)';
}

// ============================================================
// 能力建模（capabilities）
// ============================================================

/// 工具能力（服务端）
class ToolsCapability {
  /// 是否支持工具列表变更通知
  final bool listChanged;

  const ToolsCapability({this.listChanged = false});

  factory ToolsCapability.fromJson(Map<String, dynamic> json) {
    return ToolsCapability(listChanged: json['listChanged'] as bool? ?? false);
  }

  Map<String, dynamic> toJson() {
    return {if (listChanged) 'listChanged': true};
  }
}

/// 资源能力（服务端）
class ResourcesCapability {
  /// 是否支持订阅
  final bool subscribe;

  /// 是否支持资源列表变更通知
  final bool listChanged;

  const ResourcesCapability({this.subscribe = false, this.listChanged = false});

  factory ResourcesCapability.fromJson(Map<String, dynamic> json) {
    return ResourcesCapability(
      subscribe: json['subscribe'] as bool? ?? false,
      listChanged: json['listChanged'] as bool? ?? false,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      if (subscribe) 'subscribe': true,
      if (listChanged) 'listChanged': true,
    };
  }
}

/// 提示模板能力（服务端）
class PromptsCapability {
  /// 是否支持提示模板列表变更通知
  final bool listChanged;

  const PromptsCapability({this.listChanged = false});

  factory PromptsCapability.fromJson(Map<String, dynamic> json) {
    return PromptsCapability(
      listChanged: json['listChanged'] as bool? ?? false,
    );
  }

  Map<String, dynamic> toJson() {
    return {if (listChanged) 'listChanged': true};
  }
}

/// 服务端能力集合
class ServerCapabilities {
  /// 补全能力
  final bool completions;

  /// 日志能力
  final bool logging;

  /// 提示模板能力
  final PromptsCapability? prompts;

  /// 资源能力
  final ResourcesCapability? resources;

  /// 工具能力
  final ToolsCapability? tools;

  /// 实验性能力（原样透传）
  final Map<String, dynamic>? experimental;

  const ServerCapabilities({
    this.completions = false,
    this.logging = false,
    this.prompts,
    this.resources,
    this.tools,
    this.experimental,
  });

  factory ServerCapabilities.fromJson(Map<String, dynamic> json) {
    return ServerCapabilities(
      completions: json['completions'] != null,
      logging: json['logging'] != null,
      prompts: json['prompts'] is Map<String, dynamic>
          ? PromptsCapability.fromJson(json['prompts'] as Map<String, dynamic>)
          : null,
      resources: json['resources'] is Map<String, dynamic>
          ? ResourcesCapability.fromJson(
              json['resources'] as Map<String, dynamic>,
            )
          : null,
      tools: json['tools'] is Map<String, dynamic>
          ? ToolsCapability.fromJson(json['tools'] as Map<String, dynamic>)
          : null,
      experimental: json['experimental'] as Map<String, dynamic>?,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      if (completions) 'completions': {},
      if (logging) 'logging': {},
      if (prompts != null) 'prompts': prompts!.toJson(),
      if (resources != null) 'resources': resources!.toJson(),
      if (tools != null) 'tools': tools!.toJson(),
      if (experimental != null) 'experimental': experimental,
    };
  }

  /// 是否支持工具
  bool get supportsTools => tools != null;

  /// 是否支持资源
  bool get supportsResources => resources != null;

  /// 是否支持提示模板
  bool get supportsPrompts => prompts != null;
}

/// Roots 能力（客户端）
class RootsCapability {
  /// 是否支持 roots 列表变更通知
  final bool listChanged;

  const RootsCapability({this.listChanged = false});

  Map<String, dynamic> toJson() {
    return {if (listChanged) 'listChanged': true};
  }
}

/// 客户端能力集合
///
/// Azruiyoi 移动端首版不启用 sampling / elicitation / roots，
/// 因此默认全部关闭，待后续按需开启。
class ClientCapabilities {
  /// Roots 能力
  final RootsCapability? roots;

  /// 是否声明 sampling 能力
  final bool sampling;

  /// 是否声明 elicitation 能力
  final bool elicitation;

  const ClientCapabilities({
    this.roots,
    this.sampling = false,
    this.elicitation = false,
  });

  Map<String, dynamic> toJson() {
    return {
      if (roots != null) 'roots': roots!.toJson(),
      if (sampling) 'sampling': {},
      if (elicitation) 'elicitation': {},
    };
  }
}

// ============================================================
// 实现信息（clientInfo / serverInfo）
// ============================================================

/// 客户端或服务端的实现信息
class Implementation {
  /// 名称
  final String name;

  /// 版本
  final String version;

  const Implementation({required this.name, required this.version});

  factory Implementation.fromJson(Map<String, dynamic> json) {
    return Implementation(
      name: json['name'] as String? ?? '',
      version: json['version'] as String? ?? '',
    );
  }

  Map<String, dynamic> toJson() {
    return {'name': name, 'version': version};
  }

  @override
  String toString() => 'Implementation($name $version)';
}

// ============================================================
// initialize 建模
// ============================================================

/// initialize 请求参数（客户端 → 服务端）
class InitializeParams {
  /// 客户端支持的协议版本
  final String protocolVersion;

  /// 客户端能力
  final ClientCapabilities capabilities;

  /// 客户端实现信息
  final Implementation clientInfo;

  const InitializeParams({
    required this.protocolVersion,
    required this.capabilities,
    required this.clientInfo,
  });

  Map<String, dynamic> toJson() {
    return {
      'protocolVersion': protocolVersion,
      'capabilities': capabilities.toJson(),
      'clientInfo': clientInfo.toJson(),
    };
  }
}

/// initialize 响应结果（服务端 → 客户端）
class InitializeResult {
  /// 服务端决定使用的协议版本
  final String protocolVersion;

  /// 服务端能力
  final ServerCapabilities capabilities;

  /// 服务端实现信息
  final Implementation serverInfo;

  /// 服务端提供的指令文本（可选）
  final String? instructions;

  const InitializeResult({
    required this.protocolVersion,
    required this.capabilities,
    required this.serverInfo,
    this.instructions,
  });

  factory InitializeResult.fromJson(Map<String, dynamic> json) {
    return InitializeResult(
      protocolVersion: json['protocolVersion'] as String? ?? '',
      capabilities: ServerCapabilities.fromJson(
        json['capabilities'] as Map<String, dynamic>? ?? {},
      ),
      serverInfo: Implementation.fromJson(
        json['serverInfo'] as Map<String, dynamic>? ?? {},
      ),
      instructions: json['instructions'] as String?,
    );
  }

  @override
  String toString() =>
      'InitializeResult(protocolVersion: $protocolVersion, '
      'serverInfo: $serverInfo)';
}
