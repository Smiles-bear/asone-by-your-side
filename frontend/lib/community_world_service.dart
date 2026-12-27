import 'features/world/world_entries.dart';
import 'local_core/core_repository.dart';
import 'local_core/world/world_entry_store.dart';
import 'local_core/world/world_entry_contract.dart';
import 'services/provider_adapters/adapter_registry.dart';
import 'services/provider_adapters/model_output_contract.dart';
import 'services/provider_adapters/protocol_client.dart';
import 'services/provider_adapters/protocol_types.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

class CommunityWorldProposal {
  CommunityWorldProposal(
    this.assistantId,
    this.source,
    Iterable<WorldEntryDraft> entries,
  ) : entries = List.unmodifiable(entries);
  final String assistantId, source;
  final List<WorldEntryDraft> entries;
  Future<void>? _saving;
}

/// 进度与正式条目分开。每段完成后写入检查点，整批审核通过才入库。
class CommunityWorldService {
  static const maximumSourceLength = 320000;
  static const chunkSize = 12000;
  final revision = ValueNotifier<int>(0);
  final _tokens = <String, CancelToken>{};
  bool running(String id) => _running.contains(id);
  void pause(String id) => _tokens[id]?.cancel();
  static List<String> chunks(String source) {
    final parts = <String>[];
    for (int i = 0; i < source.length;) {
      var end = i + chunkSize;
      if (end >= source.length) {
        end = source.length;
      } else {
        final last = source.lastIndexOf(RegExp('[。！？\\n]'), end - 1);
        if (last >= i + chunkSize ~/ 2) end = last + 1;
        if (source.codeUnitAt(end - 1) >= 0xD800 &&
            source.codeUnitAt(end - 1) <= 0xDBFF) {
          end--;
        }
      }
      final part = source.substring(i, end);
      if (part.trim().isNotEmpty) parts.add(part);
      i = end;
    }
    return parts;
  }

  CommunityWorldService({
    required this.repository,
    required this.store,
    ProtocolClient? client,
  }) : _client = client ?? ProtocolClient();
  final CoreRepository repository;
  final WorldEntryStore store;
  final ProtocolClient _client;
  final _running = <String>{};

  Future<CommunityWorldProposal> prepare(
    String assistantId,
    String source, {
    CancelToken? cancelToken,
  }) async {
    if (source.trim().isEmpty || source.length > maximumSourceLength) {
      throw const FormatException('资料不能为空，单次最多32万字');
    }
    if (!_running.add(assistantId)) throw StateError('正在整理');
    final token = _tokens[assistantId] = cancelToken ?? CancelToken();
    revision.value++;
    try {
      final assistant = await repository.getAssistant(assistantId);
      if (assistant == null) throw StateError('助手不存在');
      final services = await repository.getModelServices();
      final service = services
          .where((s) => s.id == assistant.modelServiceId)
          .firstOrNull;
      if (service == null) throw StateError('请先配置模型服务');
      final protocol = service.protocolType == ProtocolType.auto
          ? await repository.recoverDetectedModelProtocol(service.id)
          : service.protocolType;
      if (protocol == null || protocol == ProtocolType.auto) {
        throw StateError('请先检测模型能力');
      }
      if (token.isCancelled) throw token.cancelError!;
      final pending = await store.pending(assistantId);
      if (pending != null && pending.source != source) {
        throw StateError('请先完成或删除上一项整理');
      }
      final outputs = pending?.outputs ?? <String>[];
      final parts = chunks(source);
      if (pending == null) {
        await store.checkpoint(assistantId, source, outputs);
        revision.value++;
      }
      for (final part in parts.skip(outputs.length)) {
        if (token.isCancelled) throw token.cancelError!;
        final result = await _client.completeForContract(
          adapter: AdapterRegistry.instance.get(protocol),
          baseUrl: service.baseUrl,
          apiKey: service.apiKey,
          modelId: service.model,
          providerId: service.providerId,
          adapterVersion: service.providerAdapterVersion,
          configurationFingerprint: '',
          capabilityProfile: const ModelCapabilityProfile(
            textVerdict: 'supported',
          ),
          messages: [
            {'role': 'system', 'content': worldEntryOrganizePrompt},
            {'role': 'user', 'content': part},
          ],
          contract: worldEntryOutputContract,
          maxTokens: 8192,
          cancelToken: token,
        );
        if (token.isCancelled) throw token.cancelError!;
        if (!result.success) throw StateError('整理暂停');
        receiveWorldEntries(result.text);
        outputs.add(result.text);
        await store.checkpoint(assistantId, source, outputs);
        revision.value++;
      }
      final seen = <String>{};
      return CommunityWorldProposal(
        assistantId,
        source,
        outputs
            .expand(receiveWorldEntries)
            .where(
              (e) =>
                  seen.add('${e.category}\u0000${e.title}\u0000${e.content}'),
            ),
      );
    } finally {
      _running.remove(assistantId);
      _tokens.remove(assistantId);
      revision.value++;
    }
  }

  Future<void> confirm(CommunityWorldProposal proposal) =>
      proposal._saving ??= store
          .saveReviewed(proposal.assistantId, proposal.source, proposal.entries)
          .onError<Object>((error, stack) {
            proposal._saving = null;
            Error.throwWithStackTrace(error, stack);
          });
}
