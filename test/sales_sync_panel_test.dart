import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photocafe_windows/features/sales/domain/sales_models.dart';
import 'package:photocafe_windows/features/sales/domain/sales_service.dart';
import 'package:photocafe_windows/features/sales/presentation/widgets/sales_sync_panel.dart';

SalesDiagnostics _diagnostics({
  SalesConnection connection = SalesConnection.ready,
  int pending = 0,
  int unpriced = 0,
  int failed = 0,
  bool storageUnavailable = false,
  DateTime? catalogGeneratedAt,
  List<SalesRecordIssue> issues = const [],
}) => SalesDiagnostics(
  connection: connection,
  pendingCount: pending,
  unpricedCount: unpriced,
  failedCount: failed,
  storageUnavailable: storageUnavailable,
  catalogGeneratedAt: catalogGeneratedAt,
  issues: issues,
);

class _PanelService extends SalesService {
  _PanelService(Directory directory)
    : super(
        directory: () async => directory,
        config: SalesConfig.fromEnvironment({}),
        automatic: false,
      );

  SalesDiagnostics snapshot = _diagnostics();
  Completer<void>? gate;
  bool throwOnRefresh = false;
  int refreshCalls = 0;
  int retryCalls = 0;
  int synchronizeCalls = 0;

  @override
  SalesDiagnostics get diagnostics => snapshot;

  @override
  Future<void> refreshCatalog() async {
    refreshCalls++;
    await gate?.future;
    if (throwOnRefresh) throw StateError('private diagnostic must stay hidden');
  }

  @override
  Future<void> retryRetainedFailures() async {
    retryCalls++;
    await gate?.future;
  }

  @override
  Future<void> synchronize() async {
    synchronizeCalls++;
  }
}

void main() {
  late Directory directory;
  late _PanelService service;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('photocafe-panel-test-');
    service = _PanelService(directory);
    await service.start();
  });

  tearDown(() async {
    await directory.delete(recursive: true);
  });

  Future<void> showPanel(
    WidgetTester tester, {
    Size size = const Size(900, 900),
  }) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [salesServiceProvider.overrideWith((ref) => service)],
        child: MaterialApp(
          theme: ThemeData(colorSchemeSeed: const Color(0xFF740000)),
          home: const Scaffold(
            body: SingleChildScrollView(
              padding: EdgeInsets.all(20),
              child: SalesSyncPanel(),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('unconfigured station disables network actions', (tester) async {
    service.snapshot = _diagnostics(connection: SalesConnection.unconfigured);
    await showPanel(tester);
    expect(find.text('Sales sync is not configured'), findsOneWidget);
    expect(find.text('Price catalog has not been downloaded.'), findsOneWidget);
    expect(
      tester
          .widget<OutlinedButton>(
            find.widgetWithText(OutlinedButton, 'Refresh prices'),
          )
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Retry sales sync'),
          )
          .onPressed,
      isNull,
    );
    expect(service.refreshCalls, 0);
  });

  testWidgets('retained records show price, conflict and storage guidance', (
    tester,
  ) async {
    service.snapshot = _diagnostics(
      connection: SalesConnection.needsAttention,
      pending: 3,
      unpriced: 1,
      failed: 2,
      storageUnavailable: true,
      catalogGeneratedAt: DateTime.utc(2026, 11, 10, 18, 5),
      issues: [
        SalesRecordIssue(
          'test-session',
          SalesFailure.unpriced,
          productCode: SalesProductCode.photobox,
          quantity: 2,
          occurredAt: DateTime.utc(2026, 11, 10, 18),
        ),
        const SalesRecordIssue('conflicting-session', SalesFailure.conflict),
        const SalesRecordIssue(null, SalesFailure.malformedRecord),
      ],
    );
    await showPanel(tester);
    expect(find.text('3'), findsOneWidget);
    expect(find.text('1'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
    expect(find.textContaining('2026-11-11 02:05 (Manila)'), findsOneWidget);
    expect(
      find.textContaining('Some records may only be held in memory'),
      findsOneWidget,
    );
    expect(find.textContaining('original price unresolved'), findsOneWidget);
    await tester.ensureVisible(find.text('Items needing review (3)'));
    await tester.tap(find.text('Items needing review (3)'));
    await tester.pumpAndSettle();
    expect(find.text('Photobox · Quantity 2'), findsOneWidget);
    expect(find.text('Session test-session'), findsOneWidget);
    expect(
      find.textContaining('different details for this session'),
      findsOneWidget,
    );
    expect(
      find.textContaining('A saved record could not be read'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'retry stays busy until work returns and preserves unresolved counts',
    (tester) async {
      service.snapshot = _diagnostics(pending: 1, unpriced: 1);
      service.gate = Completer<void>();
      await showPanel(tester);
      await tester.tap(find.text('Retry sales sync'));
      await tester.pump();
      expect(find.text('Retrying…'), findsOneWidget);
      expect(
        tester
            .widget<OutlinedButton>(
              find.widgetWithText(OutlinedButton, 'Refresh prices'),
            )
            .onPressed,
        isNull,
      );
      expect(service.retryCalls, 1);
      expect(service.synchronizeCalls, 0);
      service.gate!.complete();
      await tester.pumpAndSettle();
      expect(service.synchronizeCalls, 1);
      expect(find.textContaining('Retry requested.'), findsOneWidget);
      expect(find.textContaining('original price unresolved'), findsOneWidget);
      expect(service.diagnostics.unpricedCount, 1);
    },
  );

  testWidgets('refresh errors are recoverable and hide technical details', (
    tester,
  ) async {
    service.throwOnRefresh = true;
    await showPanel(tester);
    await tester.tap(find.text('Refresh prices'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Check the connection and try again'),
      findsOneWidget,
    );
    expect(find.textContaining('private diagnostic'), findsNothing);
    expect(
      tester
          .widget<OutlinedButton>(
            find.widgetWithText(OutlinedButton, 'Refresh prices'),
          )
          .onPressed,
      isNotNull,
    );
    service.throwOnRefresh = false;
    await tester.tap(find.text('Refresh prices'));
    await tester.pumpAndSettle();
    expect(service.refreshCalls, 2);
    expect(find.textContaining('Catalog check finished.'), findsOneWidget);
  });

  testWidgets('offline refresh uses diagnostics instead of reporting success', (
    tester,
  ) async {
    service.snapshot = _diagnostics(connection: SalesConnection.offline);
    await showPanel(tester, size: const Size(440, 1000));
    await tester.tap(find.text('Refresh prices'));
    await tester.pumpAndSettle();
    expect(find.text('Connection unavailable'), findsOneWidget);
    expect(find.textContaining('could not be refreshed'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
