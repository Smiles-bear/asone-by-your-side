import 'dart:async';
import 'package:asone_contracts/asone_contracts.dart';
import 'package:asone_demo_core/asone_demo_core.dart';
import 'package:azruiyoi_community/pages/capability_detection_page.dart';
import 'package:azruiyoi_community/services/capability_snapshot_receipt.dart';
import 'package:azruiyoi_community/pages/model_service_form_page.dart';
import 'package:azruiyoi_community/pages/model_service_new_page.dart';
import 'package:azruiyoi_community/services/provider_registry.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _PendingDetection extends Fake implements CapabilityDetectionApi {
  final session = Completer<CapabilityDetectionSessionApi>();

  @override
  Future<CapabilityDetectionSessionApi> createCapabilityDetectionSession({
    String? serviceId,
    Map<String, dynamic>? configData,
    Map<String, String>? discoveryCapabilities,
  }) => session.future;
}

class _DelayedDiscovery extends Fake implements ModelDiscoveryApi {
  final pending = <Completer<List<Map<String, dynamic>>>>[];

  @override
  Future<List<Map<String, dynamic>>> discoverModelsWithCredentials({
    required String baseUrl,
    required String apiKey,
    String protocolType = 'auto',
  }) {
    final request = Completer<List<Map<String, dynamic>>>();
    pending.add(request);
    return request.future;
  }
}

class _SavedSession extends Fake implements CapabilityDetectionSessionApi {
  @override
  set onProgress(void Function(int, int, String)? handler) {}
  @override
  String? get configurationFingerprint => null;
  @override
  String get resolvedProtocol => 'openai_chat';
  @override
  Future<List<ModelCapabilityProbeResult>?> run() async => const [
    ModelCapabilityProbeResult(
      capability: 'text_chat',
      verdict: ModelCapabilityVerdict.supported,
      elapsedMs: 7,
      detail: '支持',
    ),
  ];
}

class _ReceiptDetection extends Fake implements CapabilitySnapshotReceipt {
  final ids = <String?>[];
  int created = 0;
  @override
  Future<CapabilityDetectionSessionApi> createCapabilityDetectionSession({
    String? serviceId,
    Map<String, dynamic>? configData,
    Map<String, String>? discoveryCapabilities,
  }) async {
    ids.add(serviceId);
    return _SavedSession();
  }

  @override
  Future<String?> saveWithReceipt({
    String? serviceId,
    String? expectedConfigurationFingerprint,
    Map<String, dynamic>? configData,
    required List<ModelCapabilityProbeResult> results,
    required String resolvedProtocol,
  }) async {
    if (serviceId == null) created++;
    return 'service-test';
  }

  @override
  Future<Map<String, dynamic>> quickTestCapability(
    String serviceId,
    String capability,
  ) async {
    ids.add(serviceId);
    return {
      'capability': capability,
      'verdict': 'unsupported',
      'elapsed_ms': 6,
      'detail': '测试',
    };
  }
}

void main() {
  testWidgets('新建后单项重测和整页重测沿用同一配置', (tester) async {
    final api = _ReceiptDetection();
    await tester.pumpWidget(
      MaterialApp(
        home: CapabilityDetectionPage(
          capabilityDetection: api,
          configData: const {'name': 'test'},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(api.created, 1);
    await tester.tap(find.byTooltip('重测文本对话'));
    await tester.pumpAndSettle();
    expect(find.text('不支持'), findsOneWidget);
    await tester.tap(find.text('重新检测'));
    await tester.pumpAndSettle();
    expect(api.created, 1);
    expect(api.ids, [null, 'service-test', 'service-test']);
  });
  testWidgets('等待初始化时取消，迟到的检测会话不得再发起探测', (tester) async {
    final detection = _PendingDetection();
    final session = await DemoCore.withDemoSeed().capabilityDetection
        .createCapabilityDetectionSession(serviceId: 'fixture');
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.push<bool>(
                context,
                MaterialPageRoute(
                  builder: (_) => CapabilityDetectionPage(
                    capabilityDetection: detection,
                    serviceId: 'fixture',
                  ),
                ),
              ),
              child: const Text('进入检测'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('进入检测'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    await tester.tap(find.text('取消'));
    detection.session.complete(session);
    await tester.pumpAndSettle();
    expect(session.isCancelled, isTrue);
    expect(session.isCompleted, isFalse);
    expect(find.text('进入检测'), findsOneWidget);
  });

  testWidgets('手填其他已发现的模型使用对应能力，检测成功后系统返回也刷新列表', (tester) async {
    OpenCoreBinding.attach(DemoCore.withDemoSeed());
    addTearDown(OpenCoreBinding.detach);
    final discovery = _DelayedDiscovery();
    bool? saved;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                saved = await Navigator.push<bool>(
                  context,
                  MaterialPageRoute(
                    builder: (_) => ModelServiceNewPage(
                      provider: ProviderRegistry.custom,
                      discovery: discovery,
                    ),
                  ),
                );
              },
              child: const Text('新增'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('新增'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.first, 'https://models.example/v1');
    await tester.enterText(fields.at(1), 'fixture');
    await tester.pump();
    await tester.ensureVisible(find.text('检测模型'));
    await tester.tap(find.text('检测模型'));
    await tester.pump();
    discovery.pending.single.complete([
      {
        'id': 'odd',
        'capabilities': ['vision'],
      },
      {
        'id': 'old',
        'capabilities': {'vision_input': 'supported'},
      },
      {
        'id': 'new',
        'capabilities': {'vision_input': 'unsupported'},
      },
    ]);
    await tester.pumpAndSettle();
    DropdownButton<String> dropdown() => tester.widget<DropdownButton<String>>(
      find.byType(DropdownButton<String>).last,
    );
    dropdown().onChanged!('odd');
    await tester.pump();
    dropdown().onChanged!('old');
    await tester.pump();
    await tester.enterText(fields.at(2), 'new');
    await tester.pump();
    expect(dropdown().value, 'new');
    await tester.ensureVisible(find.text('检测能力'));
    await tester.tap(find.text('检测能力'));
    await tester.pumpAndSettle();
    final page = tester.widget<CapabilityDetectionPage>(
      find.byType(CapabilityDetectionPage),
    );
    expect(page.configData?['model'], 'new');
    expect(page.discoveryCapabilities, {'vision_input': 'unsupported'});
    expect(find.textContaining('检测完成'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(saved, isTrue);
    expect(find.text('新增'), findsOneWidget);
  });

  testWidgets('音频单项复测先说明费用并允许取消', (tester) async {
    final core = DemoCore.withDemoSeed();
    final service = await core.modelServices.createModelService({
      'name': '复测服务',
      'api_key': 'fixture',
      'model': 'test',
      'base_url': 'https://models.example/v1',
    });
    await tester.pumpWidget(
      MaterialApp(
        home: ModelServiceFormPage(
          service: service,
          modelServices: core.modelServices,
          capabilityDetection: core.capabilityDetection,
          showCapabilityTestsOnOpen: true,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试音频'));
    await tester.pumpAndSettle();
    expect(find.textContaining('可能产生费用'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('音频理解测试'), findsNothing);
    expect(find.text('编辑模型配置'), findsOneWidget);
  });

  testWidgets('修改连接信息后，较早的扫描不会覆盖新地址或候选模型', (tester) async {
    final discovery = _DelayedDiscovery();
    await tester.pumpWidget(
      MaterialApp(
        home: ModelServiceNewPage(
          provider: ProviderRegistry.custom,
          discovery: discovery,
        ),
      ),
    );
    final url = find.byType(TextFormField).first;
    final key = find.byType(TextFormField).at(1);
    final scan = find.text('检测模型');
    Future<void> setUrlAndScan(String address) async {
      await tester.ensureVisible(url);
      await tester.enterText(url, address);
      await tester.pump();
      await tester.ensureVisible(scan);
      await tester.tap(scan);
      await tester.pump();
    }

    await tester.enterText(key, 'fixture');
    await setUrlAndScan('https://first.example/v1');
    await setUrlAndScan('https://second.example/v1');
    discovery.pending.last.complete([
      {'id': 'current-model'},
    ]);
    await tester.pump();
    discovery.pending.first.complete([
      {'id': 'obsolete-model'},
    ]);
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextFormField>(url).controller!.text,
      'https://second.example/v1',
    );
    expect(find.text('obsolete-model', skipOffstage: false), findsNothing);
    final options = tester.widget<DropdownButton<String>>(
      find.byType(DropdownButton<String>).last,
    );
    expect(options.items!.map((option) => option.value), ['current-model']);
  });
}
