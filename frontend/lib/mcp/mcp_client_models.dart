part of 'mcp_client.dart';

// ============================================================
// 客户端数据模型（服务端返回的结构化对象）
// ============================================================

/// MCP 工具定义（tools/list 返回）
class MCPToolSpec {
  /// 工具名称
  final String name;

  /// 工具描述
  final String description;

  /// 输入 JSON Schema
  final Map<String, dynamic>? inputSchema;

  const MCPToolSpec({
    required this.name,
    required this.description,
    this.inputSchema,
  });

  factory MCPToolSpec.fromJson(Map<String, dynamic> json) {
    return MCPToolSpec(
      name: json['name'] as String? ?? '',
      description: json['description'] as String? ?? '',
      inputSchema: json['inputSchema'] as Map<String, dynamic>?,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'name': name,
      'description': description,
      if (inputSchema != null) 'inputSchema': inputSchema,
    };
  }

  @override
  String toString() => 'MCPToolSpec($name)';
}

/// MCP 资源定义（resources/list 返回）
class MCPResourceSpec {
  /// 资源 URI
  final String uri;

  /// 资源名称
  final String name;

  /// 资源描述
  final String description;

  /// MIME 类型
  final String? mimeType;

  const MCPResourceSpec({
    required this.uri,
    required this.name,
    this.description = '',
    this.mimeType,
  });

  factory MCPResourceSpec.fromJson(Map<String, dynamic> json) {
    return MCPResourceSpec(
      uri: json['uri'] as String? ?? '',
      name: json['name'] as String? ?? '',
      description: json['description'] as String? ?? '',
      mimeType: json['mimeType'] as String?,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'uri': uri,
      'name': name,
      'description': description,
      if (mimeType != null) 'mimeType': mimeType,
    };
  }
}

/// MCP 资源模板（resources/templates/list 返回）
class MCPResourceTemplateSpec {
  /// URI 模板（RFC 6570）
  final String uriTemplate;

  /// 名称
  final String name;

  /// 描述
  final String description;

  /// MIME 类型
  final String? mimeType;

  const MCPResourceTemplateSpec({
    required this.uriTemplate,
    required this.name,
    this.description = '',
    this.mimeType,
  });

  factory MCPResourceTemplateSpec.fromJson(Map<String, dynamic> json) {
    return MCPResourceTemplateSpec(
      uriTemplate: json['uriTemplate'] as String? ?? '',
      name: json['name'] as String? ?? '',
      description: json['description'] as String? ?? '',
      mimeType: json['mimeType'] as String?,
    );
  }
}

/// MCP 提示模板参数
class MCPPromptArgumentSpec {
  /// 参数名
  final String name;

  /// 参数描述
  final String description;

  /// 是否必填
  final bool required;

  const MCPPromptArgumentSpec({
    required this.name,
    this.description = '',
    this.required = false,
  });

  factory MCPPromptArgumentSpec.fromJson(Map<String, dynamic> json) {
    return MCPPromptArgumentSpec(
      name: json['name'] as String? ?? '',
      description: json['description'] as String? ?? '',
      required: json['required'] as bool? ?? false,
    );
  }
}

/// MCP 提示模板定义（prompts/list 返回）
class MCPPromptSpec {
  /// 名称
  final String name;

  /// 描述
  final String description;

  /// 参数列表
  final List<MCPPromptArgumentSpec> arguments;

  const MCPPromptSpec({
    required this.name,
    this.description = '',
    this.arguments = const [],
  });

  factory MCPPromptSpec.fromJson(Map<String, dynamic> json) {
    return MCPPromptSpec(
      name: json['name'] as String? ?? '',
      description: json['description'] as String? ?? '',
      arguments:
          (json['arguments'] as List?)
              ?.map(
                (e) =>
                    MCPPromptArgumentSpec.fromJson(e as Map<String, dynamic>),
              )
              .toList() ??
          [],
    );
  }
}

/// tools/call 结果内容项
class MCPContentItem {
  /// 内容类型（text / image / audio / resource）
  final String type;

  /// 文本内容（type=text）
  final String? text;

  /// Base64 数据（type=image/audio）
  final String? data;

  /// MIME 类型
  final String? mimeType;

  /// 资源 URI（type=resource）
  final String? resourceUri;

  /// 保留原生类型及载荷；不在此层投递媒体或解析资源。
  final Map<String, dynamic> raw;

  const MCPContentItem({
    required this.type,
    this.text,
    this.data,
    this.mimeType,
    this.resourceUri,
    this.raw = const {},
  });

  factory MCPContentItem.fromJson(Map<String, dynamic> json) {
    final type = json['type'];
    if (type is! String ||
        type.isEmpty ||
        (type == 'text' && json['text'] is! String)) {
      throw const MCPClientException(
        code: MCPClientErrorCode.malformedResult,
        message: 'MCP 内容类型或文本格式错误',
      );
    }
    for (final field in ['text', 'data', 'mimeType']) {
      if (json[field] != null && json[field] is! String) {
        throw const MCPClientException(
          code: MCPClientErrorCode.malformedResult,
          message: 'MCP 内容字段格式错误',
        );
      }
    }
    if (json['resource'] != null && json['resource'] is! Map<String, dynamic>) {
      throw const MCPClientException(
        code: MCPClientErrorCode.malformedResult,
        message: 'MCP 资源内容格式错误',
      );
    }
    final resource = json['resource'] as Map<String, dynamic>?;
    return MCPContentItem(
      type: type,
      text: json['text'] as String?,
      data: json['data'] as String?,
      mimeType: json['mimeType'] as String?,
      resourceUri: resource?['uri'] as String?,
      raw: Map<String, dynamic>.unmodifiable(json),
    );
  }
}

/// tools/call 结果
class MCPToolCallResult {
  /// 内容列表
  final List<MCPContentItem> content;

  /// 是否为工具执行错误（协议级 isError 标志）
  final bool isError;

  final Map<String, dynamic>? structuredContent;

  const MCPToolCallResult({
    required this.content,
    this.isError = false,
    this.structuredContent,
  });

  bool get hasUnsupportedContent => content.any((item) => item.type != 'text');

  /// 提取全部文本内容（以换行连接）
  String textContent() {
    return content
        .where((c) => c.type == 'text' && c.text != null)
        .map((c) => c.text!)
        .join('\n');
  }

  factory MCPToolCallResult.fromJson(Map<String, dynamic> json) {
    if ((json['content'] != null && json['content'] is! List) ||
        (json['content'] is List &&
            (json['content'] as List).any(
              (item) => item is! Map<String, dynamic>,
            )) ||
        (json['structuredContent'] != null &&
            json['structuredContent'] is! Map<String, dynamic>) ||
        (json['isError'] != null && json['isError'] is! bool) ||
        (json['content'] == null && json['structuredContent'] == null)) {
      throw const MCPClientException(
        code: MCPClientErrorCode.malformedResult,
        message: 'MCP 工具结果格式错误',
      );
    }
    return MCPToolCallResult(
      content:
          (json['content'] as List?)
              ?.map((e) => MCPContentItem.fromJson(e as Map<String, dynamic>))
              .toList() ??
          [],
      isError: json['isError'] as bool? ?? false,
      structuredContent: json['structuredContent'] as Map<String, dynamic>?,
    );
  }
}

// ============================================================
// 客户端状态与异常
// ============================================================

/// 客户端连接状态
enum MCPClientState {
  /// 未连接
  disconnected,

  /// 握手中
  connecting,

  /// 就绪（握手完成，可发请求）
  ready,
}

/// 客户端错误码
class MCPClientErrorCode {
  /// 握手失败
  static const String handshakeFailed = 'MCP_HANDSHAKE_FAILED';

  /// 协议版本不兼容
  static const String versionIncompatible = 'MCP_VERSION_INCOMPATIBLE';

  /// 未连接
  static const String notConnected = 'MCP_NOT_CONNECTED';

  /// 服务端返回 JSON-RPC 错误
  static const String rpcError = 'MCP_RPC_ERROR';

  /// 响应格式错误
  static const String malformedResult = 'MCP_MALFORMED_RESULT';

  static const String incompleteList = 'MCP_LIST_INCOMPLETE';

  MCPClientErrorCode._();
}

/// 客户端异常
class MCPClientException implements Exception {
  /// 错误码
  final String code;

  /// 错误信息
  final String message;

  /// JSON-RPC 错误码（如适用）
  final int? rpcErrorCode;

  const MCPClientException({
    required this.code,
    required this.message,
    this.rpcErrorCode,
  });

  @override
  String toString() => 'MCPClientException($code: $message)';
}

/// 有界分页结果。部分结果可展示，但不能用作全量目录替换。
class MCPListResult<T> {
  final List<T> items;
  final bool complete;
  final String? nextCursor;
  final int pages;
  final String? failure;

  MCPListResult({
    required List<T> items,
    required this.complete,
    required this.pages,
    this.nextCursor,
    this.failure,
  }) : items = List<T>.unmodifiable(items);

  List<T> requireComplete() {
    if (!complete) throw MCPIncompleteListException(this);
    return items;
  }
}

class MCPIncompleteListException extends MCPClientException {
  final MCPListResult<Object?> result;
  MCPIncompleteListException(this.result)
    : super(
        code: MCPClientErrorCode.incompleteList,
        message: 'MCP 目录同步未完成（${result.failure}）',
      );
}

/// 连接结果
class MCPConnectResult {
  /// 是否成功
  final bool success;

  /// 错误码（失败时）
  final String? errorCode;

  /// 错误信息（失败时）
  final String? errorMessage;

  /// 协商后的协议版本（成功时）
  final String? protocolVersion;

  /// 服务端信息（成功时）
  final Implementation? serverInfo;

  const MCPConnectResult._({
    required this.success,
    this.errorCode,
    this.errorMessage,
    this.protocolVersion,
    this.serverInfo,
  });

  factory MCPConnectResult.success({
    required String protocolVersion,
    required Implementation serverInfo,
  }) {
    return MCPConnectResult._(
      success: true,
      protocolVersion: protocolVersion,
      serverInfo: serverInfo,
    );
  }

  factory MCPConnectResult.error({
    required String errorCode,
    required String errorMessage,
  }) {
    return MCPConnectResult._(
      success: false,
      errorCode: errorCode,
      errorMessage: errorMessage,
    );
  }
}

// ============================================================
// MCP 客户端
// ============================================================
