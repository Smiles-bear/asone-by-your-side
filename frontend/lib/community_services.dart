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
  const ServiceProfile({
    required this.kind,
    required this.address,
    this.key = '',
    this.model = '',
    this.voice = '',
    this.tools = const [],
  });
  final ServiceKind kind;
  final String address;
  final String key;
  final String model;
  final String voice;
  final List<MCPToolSpec> tools;

  Uri get endpoint {
    final uri = Uri.parse(normalizeModelBaseUrl(address));
    if (uri.scheme != 'https' &&
        !const ['localhost', '127.0.0.1', '::1'].contains(uri.host)) {
      throw const ModelEndpointException('请使用 HTTPS 服务地址');
    }
    if (key.contains(RegExp(r'[\r\n]'))) {
      throw const ModelEndpointException('密钥格式无效');
    }
    if (kind == ServiceKind.mcp) return Uri.parse(address.trim());
    if (key.isEmpty ||
        model.isEmpty ||
        (kind == ServiceKind.speech && voice.isEmpty)) {
      throw const ModelEndpointException('请填写密钥、模型名称和所需的音色');
    }
    final path = uri.path.replaceFirst(
      RegExp(
        r'/(?:chat/completions|responses|audio/speech|audio/transcriptions|images/generations)$',
      ),
      '',
    );
    return uri.replace(path: "${path.isEmpty ? '/v1' : path}/${kind.path}");
  }

  Map<String, String> get headers => {
    if (key.isNotEmpty) 'Authorization': 'Bearer $key',
  };

  Map<String, Object?> toJson() => {
    'address': address,
    'key': key,
    'model': model,
    'voice': voice,
    'tools': [for (final tool in tools) tool.toJson()],
  };
  factory ServiceProfile.fromJson(ServiceKind kind, Map data) => ServiceProfile(
    kind: kind,
    address: data['address'] as String,
    key: data['key'] as String,
    model: data['model'] as String,
    voice: data['voice'] as String,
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
    final raw = await _secrets.read(_reference(kind.name));
    if (raw == null) return null;
    return ServiceProfile.fromJson(kind, jsonDecode(raw) as Map);
  }

  Future<void> save(ServiceProfile profile) async {
    profile.endpoint;
    if (profile.kind == ServiceKind.mcp &&
        (profile.tools.isEmpty || profile.tools.length > 16)) {
      throw const ModelEndpointException('请选取 1 到 16 个工具');
    }
    final raw = jsonEncode(profile.toJson());
    if (utf8.encode(raw).length > 65536) {
      throw const ModelEndpointException('工具定义过大，请减少已选工具');
    }
    await _secrets.write(_reference(profile.kind.name), raw);
  }

  Future<void> remove(ServiceKind kind) =>
      _secrets.delete(_reference(kind.name));
  Future<bool> get basicTools async =>
      await _secrets.read(_reference('basic')) == '1';
  Future<void> enableBasic(bool enabled) => enabled
      ? _secrets.write(_reference('basic'), '1')
      : _secrets.delete(_reference('basic'));

  Future<void> clear() async {
    for (final kind in ServiceKind.values) {
      await remove(kind);
    }
    await enableBasic(false);
  }
}
