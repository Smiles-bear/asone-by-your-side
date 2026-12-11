import 'dart:async';
import 'package:asone_contracts/asone_contracts.dart';
import 'package:azruiyoi_community/pages/model_service_new_page.dart';
import 'package:azruiyoi_community/services/provider_registry.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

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

void main() {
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
