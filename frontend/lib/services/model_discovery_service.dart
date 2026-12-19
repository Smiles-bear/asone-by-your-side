import 'package:asone_contracts/asone_contracts.dart'
    show ModelDiscoveryApi, ProtocolType;
import 'package:dio/dio.dart';

import 'model_endpoint.dart';
import 'provider_adapter.dart';
import 'provider_registry.dart';
import 'provider_adapters/adapter_helpers.dart';
import 'provider_adapters/adapter_registry.dart';

/// 模型发现服务：按提供商或凭据发起真实网络探测，返回可用模型列表。
///
/// 零闭源依赖的公开子集实现（实现公开契约 [ModelDiscoveryApi]），
/// 方法体自 ApiService 逐字提取；ApiService 对应方法委托本类。
class ModelDiscoveryService implements ModelDiscoveryApi {
  ModelDiscoveryService({Dio? dio})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 15),
              receiveTimeout: const Duration(seconds: 120),
            ),
          );

  final Dio _dio;

  /// 按 provider_id 发现模型列表（官方预置走 ProviderAdapter，返回模型及能力元数据）。
  @override
  Future<List<Map<String, dynamic>>> discoverProviderModels(
    String providerId,
    String apiKey,
  ) async {
    final definition = ProviderRegistry.instance.get(providerId);
    final results = await ProviderAdapter(
      definition,
      dio: _dio,
    ).discoverModels(apiKey);
    return results
        .map(
          (r) => {
            'id': r.id,
            if (r.capabilities != null)
              'capabilities': r.capabilities!.map(
                (k, v) => MapEntry(k, v.name),
              ),
          },
        )
        .toList();
  }

  @override
  Future<List<Map<String, dynamic>>> discoverModelsWithCredentials({
    required String baseUrl,
    required String apiKey,
    String protocolType = ProtocolType.auto,
  }) async {
    final target = normalizeModelBaseUrl(baseUrl);
    // 用户可能直接粘贴推理端点。只在扫描时去掉端点后缀，保留原始聊天地址。
    final uri = Uri.parse(target);
    final base = uri
        .replace(
          path: uri.path.replaceFirst(
            RegExp(
              r'/(?:chat/completions|responses|messages)$',
              caseSensitive: false,
            ),
            '',
          ),
        )
        .toString();
    final candidates = modelProtocolCandidates(
      baseUrl: target,
      modelId: '',
      preference: protocolType,
    );
    // Chat 与 Responses 的列表地址和鉴权完全一致，自动模式只请求一次。
    final protocols = candidates.contains(ProtocolType.openaiChat)
        ? candidates.where((p) => p != ProtocolType.openaiResponses)
        : candidates;
    DioException? lastError;
    int? accessError;
    var receivedReadablePayload = false;

    for (final protocol in protocols) {
      final adapter = AdapterRegistry.instance.get(protocol);
      final gemini = protocol == ProtocolType.gemini;
      final endpoints = switch (protocol) {
        ProtocolType.anthropicMessages ||
        ProtocolType.openaiChat ||
        ProtocolType.openaiResponses => endpointVariants(base, 'models'),
        ProtocolType.gemini => {
          joinEndpoint(protocolModelBaseUrl(base, protocol), 'models'),
          joinEndpoint(base, 'models'),
        },
        _ => [joinEndpoint(base, 'models')],
      };
      for (final endpoint in endpoints) {
        try {
          final response = await _dio.get<dynamic>(
            endpoint,
            options: Options(headers: adapter.headers(base, apiKey.trim())),
          );
          final payload = jsonObject(response.data);
          final rawModels = payload?[gemini ? 'models' : 'data'];
          if (rawModels is! List) continue;
          receivedReadablePayload = true;
          final models = modelListEntries(
            rawModels,
            gemini: gemini,
            allowName: true,
          ).toList();
          if (models.isNotEmpty) {
            models.sort(
              (a, b) => (a['id'] as String).compareTo(b['id'] as String),
            );
            return models;
          }
        } on DioException catch (error) {
          lastError = error;
          final status = error.response?.statusCode;
          if (status == 401 || status == 403 || status == 429) {
            accessError ??= status;
          }
        }
      }
    }

    if (receivedReadablePayload) return const [];
    final statusCode = accessError ?? lastError?.response?.statusCode;
    if (statusCode == 401 || statusCode == 403) {
      throw const ModelEndpointException('认证失败，请检查 API Key');
    }
    if (statusCode == 429) {
      throw const ModelEndpointException('额度不足或请求受限，请检查账户额度');
    }
    if (lastError == null) {
      throw const ModelEndpointException('接口未返回模型列表，请检查 API 地址或手动填写模型名称');
    }
    if (statusCode != null) {
      throw ModelEndpointException('模型服务请求失败（HTTP $statusCode）');
    }
    throw const ModelEndpointException('无法连接模型服务，请检查 API 地址和手机网络');
  }
}
