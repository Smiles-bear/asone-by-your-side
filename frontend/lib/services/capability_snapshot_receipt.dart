import 'package:asone_contracts/asone_contracts.dart';

/// 保存成功时返回真实服务 ID。后续复测只更新这个服务。
abstract interface class CapabilitySnapshotReceipt
    implements CapabilityDetectionApi {
  Future<String?> saveWithReceipt({
    String? serviceId,
    String? expectedConfigurationFingerprint,
    Map<String, dynamic>? configData,
    required List<ModelCapabilityProbeResult> results,
    required String resolvedProtocol,
  });
}
