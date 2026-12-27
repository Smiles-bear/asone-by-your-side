import 'dart:convert';

import 'services/model_endpoint.dart';
import 'services/model_secret_store.dart';

import 'mcp/mcp_client.dart';

enum ServiceKind {
  speech('语音合成', 'audio/speech', 'tts-1'),
  transcript('语音输入转写', 'audio/transcriptions', 'whisper-1'),
  image('对话生图', 'images/generations', 'gpt-image-1'),
  mcp('自配 MCP', '', '');

  const ServiceKind(this.label, this.path, this.initialModel);
  final String label;
  final String path;
  final String initialModel;
}

class ServiceProfile {
  static const local = ServiceProfile(
    kind: ServiceKind.transcript,
    address: '',
    model: 'SenseVoice',
  );
  const ServiceProfile({
    required this.kind,
    required this.address,
    this.key = '',
    this.model = '',
    this.voice = '',
    this.tools = const [],
    this.extraHeaders = const {},
    this.enabled = true,
  });
  final ServiceKind kind;
  final String address;
  final String key;
  final String model;
  final String voice;
  final List<MCPToolSpec> tools;
  final Map<String, String> extraHeaders;
  final bool enabled;

  static Map<String, String> parseHeaders(String value) {
    if (value.trim().isEmpty) return {};
    try {
      final map = Map<String, String>.from(jsonDecode(value) as Map);
      if (map.length > 12) throw const FormatException();
      final names = <String>{};
      for (final entry in map.entries) {
        final key = entry.key.toLowerCase();
        if (!RegExp(r'^[a-z][a-z0-9-]{0,62}$').hasMatch(key) ||
            !names.add(key) ||
            const {
              'host',
              'content-length',
              'content-type',
              'transfer-encoding',
              'connection',
              'accept',
              'cookie',
              'upgrade',
              'proxy-authorization',
              'te',
              'trailer',
              'expect',
              'via',
              'forwarded',
            }.contains(key) ||
            key.startsWith('mcp-') ||
            key.startsWith('x-forwarded-') ||
            entry.value.length > 4096 ||
            !RegExp(r'^[ -~]+$').hasMatch(entry.value)) {
          throw const FormatException();
        }
      }
      return map;
    } catch (_) {
      throw const ModelEndpointException('请求头需为 JSON 字符串键值对，请检查名称和内容');
    }
  }

  Uri get endpoint {
    final uri = Uri.parse(normalizeModelBaseUrl(address));
    if (uri.scheme != 'https' &&
        !const ['localhost', '127.0.0.1', '::1'].contains(uri.host)) {
      throw const ModelEndpointException('请使用 HTTPS 服务地址');
    }
    if (key.contains(RegExp(r'[\r\n]'))) {
      throw const ModelEndpointException('密钥格式无效');
    }
    if (kind == ServiceKind.mcp) {
      parseHeaders(jsonEncode(extraHeaders));
      if (key.isNotEmpty &&
          extraHeaders.keys.any((k) => k.toLowerCase() == 'authorization')) {
        throw const ModelEndpointException('请勿同时填写令牌和 Authorization 请求头');
      }
      return Uri.parse(address.trim());
    }
    if (key.isEmpty ||
        model.isEmpty ||
        (kind == ServiceKind.speech && voice.isEmpty)) {
      throw const ModelEndpointException('请填写密钥、模型名称和所需的音色');
    }
    final path = uri.path.replaceFirst(
      RegExp(
        r'/(?:chat/completions|responses|audio/speech|audio/transcriptions|images/generations|images/edits|models)$',
      ),
      '',
    );
    return uri.replace(path: "${path.isEmpty ? '/v1' : path}/${kind.path}");
  }

  Map<String, String> get headers => {
    if (kind == ServiceKind.mcp) ...extraHeaders,
    if (key.isNotEmpty) 'Authorization': 'Bearer $key',
  };

  Map<String, Object?> toJson() => {
    'address': address,
    'key': key,
    'model': model,
    'voice': voice,
    if (!enabled) 'enabled': false,
    if (extraHeaders.isNotEmpty) 'headers': extraHeaders,
    'tools': [for (final tool in tools) tool.toJson()],
  };
  factory ServiceProfile.fromJson(ServiceKind kind, Map data) => ServiceProfile(
    kind: kind,
    address: data['address'] as String,
    key: data['key'] as String,
    model: data['model'] as String,
    voice: data['voice'] as String,
    enabled: data['enabled'] != false,
    extraHeaders: Map<String, String>.from(data['headers'] as Map? ?? {}),
    tools: [
      for (final item in data['tools'] as List) MCPToolSpec.fromJson(item),
    ],
  );
}

/// 同一个助手的服务资料与授权一起保存，不写入聊天上下文或普通偏好。
class CommunityServices {
  CommunityServices(this.assistantId, {ModelSecretStore? secrets})
    : _secrets = secrets ?? createDefaultModelSecretStore() {
    if (assistantId.trim().isEmpty) throw ArgumentError('缺少助手');
  }
  final String assistantId;
  final ModelSecretStore _secrets;
  String _reference(String name) => 'community-services:$assistantId:$name';

  Future<ServiceProfile?> read(ServiceKind kind) async {
    if (kind == ServiceKind.mcp) return (await mcpProfiles()).firstOrNull;
    final raw = await _secrets.read(_reference(kind.name));
    if (raw == null) return null;
    return ServiceProfile.fromJson(kind, jsonDecode(raw) as Map);
  }

  Future<List<ServiceProfile>> mcpProfiles() async {
    final raw = await _secrets.read(_reference(ServiceKind.mcp.name));
    if (raw == null) return [];
    final value = jsonDecode(raw);
    return [
      for (final row in value is List ? value : [value])
        ServiceProfile.fromJson(ServiceKind.mcp, row as Map),
    ];
  }

  static List<ServiceProfile> previewMcp(String json) {
    if (json.length > 65536) {
      throw const FormatException('配置过大');
    }
    final root = jsonDecode(json);
    if (root is! Map || root['mcpServers'] is! Map) {
      throw const FormatException('请提供 mcpServers');
    }
    final items = <ServiceProfile>[];
    final urls = <String>{};
    for (final entry in (root['mcpServers'] as Map).entries) {
      final value = entry.value;
      if (value is! Map ||
          value['url'] is! String ||
          value.containsKey('command') ||
          !const {
            'http',
            'streamable-http',
            'streamable_http',
            'streamableHttp',
          }.contains(value['type'] ?? 'http')) {
        throw const FormatException('仅支持 Streamable HTTP');
      }
      final server = ServiceProfile(
        kind: ServiceKind.mcp,
        address: (value['url'] as String).trim(),
        model: entry.key as String,
        key: (value['bearerToken'] as String? ?? '').trim(),
        extraHeaders: ServiceProfile.parseHeaders(
          jsonEncode(value['headers'] ?? {}),
        ),
        enabled: false,
      );
      server.endpoint;
      if (urls.add(server.address)) items.add(server);
    }
    if (items.isEmpty || items.length > 32) {
      throw const FormatException('请导入 1 到 32 个服务');
    }
    return items;
  }

  Future<int> importMcp(String json) async {
    final items = await mcpProfiles();
    final start = items.length;
    for (final candidate in previewMcp(json)) {
      if (!items.any(
        (p) => p.address == candidate.address || p.model == candidate.model,
      )) {
        items.add(candidate);
      }
    }
    final raw = jsonEncode(items);
    if (items.length > 32 || utf8.encode(raw).length > 65536) {
      throw const ModelEndpointException('配置过多，请减少服务数量');
    }
    if (items.length > start) {
      await _secrets.write(_reference(ServiceKind.mcp.name), raw);
    }
    return items.length - start;
  }

  Future<void> removeMcp(String address) async {
    final items = await mcpProfiles();
    items.removeWhere((p) => p.address == address);
    if (items.isEmpty) return remove(ServiceKind.mcp);
    await _secrets.write(_reference(ServiceKind.mcp.name), jsonEncode(items));
  }

  Future<void> save(ServiceProfile profile, {String? replacing}) async {
    profile.endpoint;
    if (profile.kind == ServiceKind.mcp &&
        (profile.tools.isEmpty || profile.tools.length > 16)) {
      throw const ModelEndpointException('请选取 1 到 16 个工具');
    }
    var raw = jsonEncode(profile.toJson());
    if (profile.kind == ServiceKind.mcp) {
      final items = await mcpProfiles();
      final index = items.indexWhere(
        (p) => p.address == (replacing ?? profile.address),
      );
      if (replacing != null &&
          profile.address != replacing &&
          items.any((p) => p.address == profile.address)) {
        throw const ModelEndpointException('该服务地址已存在，请编辑已有服务');
      }
      if (index < 0) {
        items.add(profile);
      } else {
        items[index] = profile;
      }
      if (items.fold<int>(0, (sum, p) => sum + p.tools.length) > 16) {
        throw const ModelEndpointException('每位助手最多授权 16 个 MCP 工具');
      }
      raw = jsonEncode(items);
    }
    if (utf8.encode(raw).length > 65536) {
      throw const ModelEndpointException('工具定义过大，请减少已选工具');
    }
    await _secrets.write(_reference(profile.kind.name), raw);
  }

  Future<void> remove(ServiceKind kind) async {
    if (kind == ServiceKind.speech) {
      await _secrets.delete(_reference('speechMode'));
      await _secrets.delete(_reference('autoPlay'));
    }
    await _secrets.delete(_reference(kind.name));
  }

  Future<bool> get basicTools async =>
      await _secrets.read(_reference('basic')) == '1';
  Future<void> enableBasic(bool enabled) => enabled
      ? _secrets.write(_reference('basic'), '1')
      : _secrets.delete(_reference('basic'));

  Future<String> get speechMode async =>
      await _secrets.read(_reference('speechMode')) ?? 'text';
  Future<bool> get autoPlay async =>
      await _secrets.read(_reference('autoPlay')) == '1';
  Future<void> setSpeechMode(String value) async {
    if (!const {'text', 'voice', 'voice_text', 'auto'}.contains(value)) {
      throw ArgumentError.value(value);
    }
    await _secrets.write(_reference('speechMode'), value);
  }

  Future<void> setAutoPlay(bool value) =>
      _secrets.write(_reference('autoPlay'), value ? '1' : '0');

  Future<bool> get localEnabled async =>
      await _secrets.read(_reference('localStt')) == '1';
  Future<void> setLocal(bool enabled) => enabled
      ? _secrets.write(_reference('localStt'), '1')
      : _secrets.delete(_reference('localStt'));
  Future<ServiceProfile?> recognition() async => await localEnabled
      ? ServiceProfile.local
      : await read(ServiceKind.transcript);

  Future<void> clear() async {
    await setLocal(false);
    for (final kind in ServiceKind.values) {
      await remove(kind);
    }
    await enableBasic(false);
  }
}
