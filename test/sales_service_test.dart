import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:photocafe_windows/core/identifiers/session_id.dart';
import 'package:photocafe_windows/features/frame_catalog/domain/frame_catalog_models.dart';
import 'package:photocafe_windows/features/sales/domain/sales_models.dart';
import 'package:photocafe_windows/features/sales/domain/sales_service.dart';

const _versionOne = '11111111-1111-4111-8111-111111111111';
const _versionTwo = '22222222-2222-4222-8222-222222222222';
const _saleId = '33333333-3333-4333-8333-333333333333';

Map<String, Object?> _catalog(String version) => {
  'generatedAt': '2026-11-10T00:00:00.000Z',
  'products': [
    for (final code in SalesProductCode.values)
      {
        'code': code.name,
        'name': code.name,
        'priceVersionId': version,
        'unitPriceMinor': 10000,
        'currency': 'PHP',
      },
  ],
};

class _Backend {
  Map<String, Object?> catalog = _catalog(_versionOne);
  final bodies = <Map<String, Object?>>[];
  final authorization = <String?>[];
  final statuses = <int>[];
  bool timeoutNext = false;
  bool catalogOffline = false;
  bool badAcknowledgement = false;
  String acknowledgementId = _saleId;
  int catalogRequests = 0;
  Completer<void>? postStarted;
  Completer<void>? postGate;

  Dio client() {
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          authorization.add(options.headers['Authorization'] as String?);
          if (options.uri.path == '/api/kiosk/catalog') {
            catalogRequests++;
            handler.resolve(
              Response<Object?>(
                requestOptions: options,
                statusCode: catalogOffline ? 503 : 200,
                data: catalogOffline ? null : catalog,
              ),
            );
            return;
          }
          expect(options.uri.path, '/api/ingest/sales');
          bodies.add(Map<String, Object?>.from(options.data as Map));
          postStarted?.complete();
          postStarted = null;
          if (postGate != null) await postGate!.future;
          if (timeoutNext) {
            timeoutNext = false;
            handler.reject(
              DioException(
                requestOptions: options,
                type: DioExceptionType.receiveTimeout,
              ),
            );
            return;
          }
          final status = statuses.isEmpty ? 201 : statuses.removeAt(0);
          handler.resolve(
            Response<Object?>(
              requestOptions: options,
              statusCode: status,
              data: badAcknowledgement
                  ? '<html>not an acknowledgement</html>'
                  : {'saleId': acknowledgementId},
            ),
          );
        },
      ),
    );
    return dio;
  }
}

// Flutter's test binding replaces HttpClient with an always-400 fake. Only this
// loopback fixture uses a real client; no external endpoint is configured.
class _LoopbackHttpOverrides extends HttpOverrides {}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.path);
  final String path;

  @override
  Future<String> getApplicationSupportPath() async => path;
}

SalesConfig _config() => SalesConfig.fromEnvironment({
  'PHOTOCAFE_BACKOFFICE_URL': 'http://127.0.0.1:4567',
  'PHOTOCAFE_KIOSK_API_KEY': 'fixture-only-key',
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  final services = <SalesService>[];

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('sales-service-test-');
  });

  SalesService makeService(_Backend backend, {DateTime Function()? clock}) {
    final service = SalesService(
      directory: () async => directory,
      config: _config(),
      dio: backend.client(),
      clock: clock,
      automatic: false,
    );
    services.add(service);
    return service;
  }

  tearDown(() async {
    for (final service in services) {
      service.dispose();
    }
    services.clear();
    await directory.delete(recursive: true);
  });

  test(
    'modes map to four reporting products, including Arcade Classic variants',
    () {
      expect(
        salesProductForMode(KioskMode.classicPortrait),
        SalesProductCode.photostrip,
      );
      expect(
        salesProductForMode(KioskMode.classicLandscape),
        SalesProductCode.photostrip,
      );
      expect(
        salesProductForMode(KioskMode.classicPhotobox),
        SalesProductCode.photobox,
      );
      expect(
        salesProductForMode(KioskMode.keychain),
        SalesProductCode.keychain,
      );
      expect(
        salesProductForMode(KioskMode.flipbook),
        SalesProductCode.flipbook,
      );
      expect(
        salesProductForMode(modeForVariant(ClassicVariant.landscape)),
        SalesProductCode.photostrip,
      );
      expect(
        salesProductForMode(modeForVariant(ClassicVariant.photobox)),
        SalesProductCode.photobox,
      );
      expect(isUuid(newSessionId()), isTrue);
      expect(newSessionId(), isNot(newSessionId()));
    },
  );

  test(
    'first success freezes quantity and payload across timeout, backoff and restart',
    () async {
      final backend = _Backend()..timeoutNext = true;
      var now = DateTime.utc(2026, 11, 10, 0, 0, 0, 123, 456);
      final service = makeService(backend, clock: () => now);
      await service.start();
      await service.refreshCatalog();
      final id = newSessionId();
      await Future.wait([
        service.recordSuccess(
          sessionId: id,
          mode: KioskMode.classicLandscape,
          quantity: 2,
        ),
        service.recordSuccess(
          sessionId: id,
          mode: KioskMode.classicPhotobox,
          quantity: 9,
        ),
      ]);
      await service.synchronize();
      expect(backend.bodies, hasLength(1));
      expect(backend.bodies.single.keys.toSet(), {
        'sessionId',
        'productCode',
        'priceVersionId',
        'quantity',
        'occurredAt',
      });
      expect(backend.bodies.single, {
        'sessionId': id,
        'productCode': 'photostrip',
        'priceVersionId': _versionOne,
        'quantity': 2,
        'occurredAt': '2026-11-10T00:00:00.123Z',
      });
      await service.synchronize();
      expect(backend.bodies, hasLength(1));
      now = now.add(const Duration(seconds: 10));
      backend.statuses.add(503);
      await service.synchronize();
      expect(backend.bodies, hasLength(2));
      expect(service.diagnostics.pendingCount, 1);

      final restarted = makeService(backend, clock: () => now);
      await restarted.start();
      await restarted.synchronize();
      expect(backend.bodies, hasLength(3));
      expect(
        backend.bodies.every(
          (body) => jsonEncode(body) == jsonEncode(backend.bodies.first),
        ),
        isTrue,
      );
      expect(restarted.diagnostics.pendingCount, 0);
      expect(backend.authorization, everyElement('Bearer fixture-only-key'));
    },
  );

  test(
    'cached price version is retained after catalog update and offline restart',
    () async {
      final backend = _Backend();
      final service = makeService(backend);
      await service.start();
      await service.refreshCatalog();
      final first = newSessionId();
      await service.recordSuccess(
        sessionId: first,
        mode: KioskMode.keychain,
        quantity: 4,
      );
      backend.catalog = _catalog(_versionTwo);
      await service.refreshCatalog();
      final second = newSessionId();
      await service.recordSuccess(
        sessionId: second,
        mode: KioskMode.flipbook,
        quantity: 1,
      );

      backend.catalogOffline = true;
      final restarted = makeService(backend);
      await restarted.start();
      expect(
        restarted.catalog!.products[SalesProductCode.flipbook]!.priceVersionId,
        _versionTwo,
      );
      await restarted.synchronize();
      final byId = {for (final body in backend.bodies) body['sessionId']: body};
      expect(byId[first]!['priceVersionId'], _versionOne);
      expect(byId[second]!['priceVersionId'], _versionTwo);
      expect(byId[first]!['quantity'], 4);
      expect(byId[second]!['quantity'], 1);
    },
  );

  test(
    'recovers a cached price after startup storage fails while offline',
    () async {
      await File(
        '${directory.path}/catalog.json',
      ).writeAsString(jsonEncode(_catalog(_versionOne)), flush: true);
      final backend = _Backend()..catalogOffline = true;
      var storageAvailable = false;
      final service = SalesService(
        directory: () async {
          if (!storageAvailable) {
            throw const FileSystemException('startup failure');
          }
          return directory;
        },
        config: _config(),
        dio: backend.client(),
        automatic: false,
      );
      services.add(service);
      await service.start();
      final earlyId = newSessionId();
      await service.recordSuccess(
        sessionId: earlyId,
        mode: KioskMode.keychain,
        quantity: 1,
      );
      expect(service.diagnostics.unpricedCount, 1);

      storageAvailable = true;
      await service.synchronize();
      expect(
        service.catalog?.products[SalesProductCode.keychain]?.priceVersionId,
        _versionOne,
      );
      expect(service.diagnostics.connection, SalesConnection.offline);
      expect(service.diagnostics.storageUnavailable, isFalse);
      final laterId = newSessionId();
      await service.recordSuccess(
        sessionId: laterId,
        mode: KioskMode.keychain,
        quantity: 2,
      );
      final early =
          jsonDecode(
                await File(
                  '${directory.path}/outbox/$earlyId.json',
                ).readAsString(),
              )
              as Map;
      final later =
          jsonDecode(
                await File(
                  '${directory.path}/outbox/$laterId.json',
                ).readAsString(),
              )
              as Map;
      expect(early['priceVersionId'], isNull);
      expect(later['priceVersionId'], _versionOne);
      expect(later['quantity'], 2);
      expect(service.diagnostics.unpricedCount, 1);
    },
  );

  test(
    'restart reuses the existing session event when success is repeated',
    () async {
      final backend = _Backend();
      final first = makeService(backend);
      await first.start();
      await first.refreshCatalog();
      final id = newSessionId();
      await first.recordSuccess(
        sessionId: id,
        mode: KioskMode.keychain,
        quantity: 2,
      );
      final original = await File(
        '${directory.path}/outbox/$id.json',
      ).readAsString();

      final restarted = makeService(backend);
      await restarted.start();
      await restarted.recordSuccess(
        sessionId: id,
        mode: KioskMode.classicPhotobox,
        quantity: 9,
      );
      await restarted.synchronize();
      expect(backend.bodies.single, jsonDecode(original));
      expect(restarted.diagnostics.pendingCount, 0);
    },
  );

  test(
    'an empty downloaded catalog replaces the last eligible products',
    () async {
      final backend = _Backend();
      final service = makeService(backend);
      await service.start();
      await service.refreshCatalog();
      backend.catalog = {
        'generatedAt': '2026-11-10T01:00:00.000Z',
        'products': <Object?>[],
      };
      await service.refreshCatalog();
      final restarted = makeService(backend);
      await restarted.start();
      expect(restarted.catalog!.products, isEmpty);
      await restarted.recordSuccess(
        sessionId: newSessionId(),
        mode: KioskMode.flipbook,
        quantity: 1,
      );
      expect(restarted.diagnostics.unpricedCount, 1);
    },
  );

  test(
    'catalog refresh and event delivery do not overlap on the client',
    () async {
      final backend = _Backend();
      final service = makeService(backend);
      await service.start();
      await service.refreshCatalog();
      await service.recordSuccess(
        sessionId: newSessionId(),
        mode: KioskMode.keychain,
        quantity: 1,
      );
      backend.postStarted = Completer<void>();
      backend.postGate = Completer<void>();
      final syncing = service.synchronize();
      await backend.postStarted!.future;
      final catalogRequests = backend.catalogRequests;
      final refreshing = service.refreshCatalog();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(backend.catalogRequests, catalogRequests);
      backend.postGate!.complete();
      await Future.wait([syncing, refreshing]);
      expect(backend.catalogRequests, catalogRequests + 1);
    },
  );

  test(
    'never-downloaded price stays unresolved after later catalog refresh',
    () async {
      final backend = _Backend()..catalogOffline = true;
      final service = makeService(backend);
      await service.start();
      final id = newSessionId();
      await service.recordSuccess(
        sessionId: id,
        mode: KioskMode.classicPhotobox,
        quantity: 3,
      );
      expect(service.diagnostics.unpricedCount, 1);
      backend.catalogOffline = false;
      await service.refreshCatalog();
      await service.synchronize();
      expect(service.diagnostics.unpricedCount, 1);
      expect(backend.bodies, isEmpty);
      final saved =
          jsonDecode(
                await File('${directory.path}/outbox/$id.json').readAsString(),
              )
              as Map;
      expect(saved['priceVersionId'], isNull);
      final restarted = makeService(backend);
      await restarted.start();
      expect(
        restarted.diagnostics.issues.single.failure,
        SalesFailure.unpriced,
      );
    },
  );

  test(
    'permanent errors and invalid acknowledgements stay on disk until staff retries',
    () async {
      final backend = _Backend()..statuses.add(401);
      final service = makeService(backend);
      await service.start();
      await service.refreshCatalog();
      final id = newSessionId();
      await service.recordSuccess(
        sessionId: id,
        mode: KioskMode.flipbook,
        quantity: 1,
      );
      await service.synchronize();
      expect(
        service.diagnostics.issues.single.failure,
        SalesFailure.unauthorized,
      );
      expect(await File('${directory.path}/outbox/$id.json').exists(), isTrue);
      final restarted = makeService(backend);
      await restarted.start();
      await restarted.synchronize();
      expect(backend.bodies, hasLength(1));
      expect(restarted.diagnostics.failedCount, 1);
      await restarted.retryRetainedFailures();
      backend.badAcknowledgement = true;
      await restarted.synchronize();
      expect(
        restarted.diagnostics.issues.single.failure,
        SalesFailure.rejected,
      );
      expect(restarted.diagnostics.pendingCount, 1);
      backend.badAcknowledgement = false;
      backend.acknowledgementId = 'not-a-uuid';
      await restarted.retryRetainedFailures();
      await restarted.synchronize();
      expect(
        restarted.diagnostics.issues.single.failure,
        SalesFailure.rejected,
      );
      expect(restarted.diagnostics.pendingCount, 1);
      backend.acknowledgementId = _saleId;
      await restarted.retryRetainedFailures();
      await restarted.synchronize();
      expect(restarted.diagnostics.pendingCount, 0);
    },
  );

  test(
    'rate limits back off and a conflict stays retained across restart',
    () async {
      final backend = _Backend()..statuses.addAll([429, 409]);
      var now = DateTime.utc(2026, 11, 10);
      final service = makeService(backend, clock: () => now);
      await service.start();
      await service.refreshCatalog();
      await service.recordSuccess(
        sessionId: newSessionId(),
        mode: KioskMode.flipbook,
        quantity: 1,
      );
      await service.synchronize();
      now = now.add(const Duration(seconds: 1));
      await service.synchronize();
      expect(backend.bodies, hasLength(1));
      now = now.add(const Duration(seconds: 20));
      await service.synchronize();
      expect(service.diagnostics.issues.single.failure, SalesFailure.conflict);

      final restarted = makeService(backend, clock: () => now);
      await restarted.start();
      await restarted.synchronize();
      expect(backend.bodies, hasLength(2));
      expect(
        restarted.diagnostics.issues.single.failure,
        SalesFailure.conflict,
      );
      await restarted.retryRetainedFailures();
      await restarted.synchronize();
      expect(restarted.diagnostics.pendingCount, 0);
      expect(
        backend.bodies.every(
          (body) => jsonEncode(body) == jsonEncode(backend.bodies.first),
        ),
        isTrue,
      );
    },
  );

  test(
    'disk failure remains visible and retries locally without changing its frozen data',
    () async {
      var writable = false;
      final backend = _Backend();
      final service = SalesService(
        directory: () async {
          if (!writable) throw const FileSystemException('fixture failure');
          return directory;
        },
        config: SalesConfig.fromEnvironment({}),
        dio: backend.client(),
        automatic: false,
      );
      services.add(service);
      await service.start();
      final id = newSessionId();
      await service.recordSuccess(
        sessionId: id,
        mode: KioskMode.keychain,
        quantity: 2,
      );
      expect(service.diagnostics.storageUnavailable, isTrue);
      expect(service.diagnostics.pendingCount, 1);
      writable = true;
      await service.synchronize();
      expect(service.diagnostics.storageUnavailable, isFalse);
      expect(service.diagnostics.unpricedCount, 1);
      final saved =
          jsonDecode(
                await File('${directory.path}/outbox/$id.json').readAsString(),
              )
              as Map;
      expect(saved['quantity'], 2);
      expect(saved['priceVersionId'], isNull);
    },
  );

  test(
    'complete interrupted file is recovered and malformed files are preserved',
    () async {
      final outbox = await Directory('${directory.path}/outbox').create();
      final event = SalesEvent(
        sessionId: newSessionId(),
        productCode: SalesProductCode.flipbook,
        priceVersionId: null,
        quantity: 1,
        occurredAt: DateTime.utc(2026),
      );
      await File(
        '${outbox.path}/complete.pending',
      ).writeAsString(jsonEncode(event.toJson()), flush: true);
      final bad = await File(
        '${outbox.path}/broken.pending',
      ).writeAsString('{');
      final failed = SalesEvent(
        sessionId: newSessionId(),
        productCode: SalesProductCode.keychain,
        priceVersionId: _versionOne,
        quantity: 1,
        occurredAt: DateTime.utc(2026),
      );
      await File(
        '${outbox.path}/${failed.sessionId}.json',
      ).writeAsString(jsonEncode(failed.toJson()), flush: true);
      await File(
        '${outbox.path}/${failed.sessionId}.failure-pending',
      ).writeAsString('conflict', flush: true);
      final backend = _Backend();
      final service = makeService(backend);
      await service.start();
      expect(
        await File('${outbox.path}/${event.sessionId}.json').exists(),
        isTrue,
      );
      expect(await bad.exists(), isTrue);
      expect(service.diagnostics.unpricedCount, 1);
      expect(service.diagnostics.failedCount, 2);
      expect(
        service.diagnostics.issues.map((issue) => issue.failure),
        contains(SalesFailure.conflict),
      );
      await service.synchronize();
      expect(backend.bodies, isEmpty);
    },
  );

  test(
    'an incomplete failure marker blocks delivery for staff inspection',
    () async {
      final outbox = await Directory('${directory.path}/outbox').create();
      final event = SalesEvent(
        sessionId: newSessionId(),
        productCode: SalesProductCode.keychain,
        priceVersionId: _versionOne,
        quantity: 1,
        occurredAt: DateTime.utc(2026),
      );
      await File(
        '${outbox.path}/${event.sessionId}.json',
      ).writeAsString(jsonEncode(event.toJson()), flush: true);
      final incomplete = await File(
        '${outbox.path}/${event.sessionId}.failure-pending',
      ).writeAsString('conf', flush: true);
      final backend = _Backend();
      final service = makeService(backend);
      await service.start();
      await service.synchronize();
      expect(backend.bodies, isEmpty);
      expect(await incomplete.exists(), isTrue);
      expect(
        service.diagnostics.issues.map((issue) => issue.failure),
        contains(SalesFailure.malformedRecord),
      );
    },
  );

  test(
    'real HTTP retains an HTML acknowledgement and retries the same body',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final bodies = <String>[];
      final authorization = <String?>[];
      var returnHtml = true;
      server.listen((request) async {
        authorization.add(
          request.headers.value(HttpHeaders.authorizationHeader),
        );
        if (request.uri.path == '/api/kiosk/catalog') {
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(_catalog(_versionOne)));
        } else {
          bodies.add(await utf8.decoder.bind(request).join());
          request.response.headers.contentType = returnHtml
              ? ContentType.html
              : ContentType.json;
          request.response.write(
            returnHtml ? '<html>proxy</html>' : jsonEncode({'saleId': _saleId}),
          );
        }
        await request.response.close();
      });
      final service = SalesService(
        directory: () async => directory,
        config: SalesConfig.fromEnvironment({
          'PHOTOCAFE_BACKOFFICE_URL': 'http://127.0.0.1:${server.port}',
          'PHOTOCAFE_KIOSK_API_KEY': 'fixture-only-key',
        }),
        automatic: false,
      );
      services.add(service);
      await service.start();
      await service.refreshCatalog();
      await service.recordSuccess(
        sessionId: newSessionId(),
        mode: KioskMode.classicPortrait,
        quantity: 3,
      );
      await service.synchronize();
      expect(service.diagnostics.issues.single.failure, SalesFailure.rejected);
      expect(service.diagnostics.pendingCount, 1);
      await for (final entry in directory.list(recursive: true)) {
        if (entry is File) {
          expect(
            await entry.readAsString(),
            isNot(contains('fixture-only-key')),
          );
        }
      }
      returnHtml = false;
      await service.retryRetainedFailures();
      await service.synchronize();
      expect(service.diagnostics.pendingCount, 0);
      expect(bodies, hasLength(2));
      expect(bodies[1], bodies[0]);
      expect(authorization, everyElement('Bearer fixture-only-key'));
    }, _LoopbackHttpOverrides()),
  );

  test(
    'sales provider loads bundled settings and rejects an insecure origin',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final previousPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _TestPaths(directory.path);
      final authorization = <String?>[];
      final paths = <String>[];
      server.listen((request) async {
        paths.add(request.uri.path);
        authorization.add(
          request.headers.value(HttpHeaders.authorizationHeader),
        );
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(_catalog(_versionOne)));
        await request.response.close();
      });
      try {
        dotenv.testLoad(
          fileInput:
              'PHOTOCAFE_BACKOFFICE_URL=http://127.0.0.1:${server.port}\n'
              'PHOTOCAFE_KIOSK_API_KEY=fixture-only-key',
        );
        final container = ProviderContainer();
        final service = container.read(salesServiceProvider);
        await service.synchronize();
        expect(service.diagnostics.connection, SalesConnection.ready);
        expect(service.catalog?.products, isNotEmpty);
        expect(paths, everyElement('/api/kiosk/catalog'));
        expect(authorization, isNotEmpty);
        expect(authorization, everyElement('Bearer fixture-only-key'));
        container.dispose();

        dotenv.testLoad(
          fileInput:
              'PHOTOCAFE_BACKOFFICE_URL=http://example.com\n'
              'PHOTOCAFE_KIOSK_API_KEY=fixture-only-key',
        );
        final invalidContainer = ProviderContainer();
        final invalidService = invalidContainer.read(salesServiceProvider);
        await invalidService.synchronize();
        expect(
          invalidService.diagnostics.connection,
          SalesConnection.invalidConfiguration,
        );
        invalidContainer.dispose();
      } finally {
        dotenv.clean();
        PathProviderPlatform.instance = previousPaths;
        await server.close(force: true);
      }
    }, _LoopbackHttpOverrides()),
    skip:
        Platform.environment.containsKey('PHOTOCAFE_BACKOFFICE_URL') ||
            Platform.environment.containsKey('PHOTOCAFE_KIOSK_API_KEY')
        ? 'Run without sales process overrides to test the bundled settings.'
        : false,
  );

  test(
    'configuration accepts only protected origins and never logs the key',
    () async {
      for (final url in [
        'http://example.com',
        'https://user:pass@example.com',
        'https://example.com/?secret=x',
        'https://example.com/path',
      ]) {
        final config = SalesConfig.fromEnvironment({
          'PHOTOCAFE_BACKOFFICE_URL': url,
          'PHOTOCAFE_KIOSK_API_KEY': 'fixture-only-key',
        });
        expect(config.connection, SalesConnection.invalidConfiguration);
      }
      expect(_config().connection, SalesConnection.ready);
      final lines = <String>[];
      await runZoned(
        () async {
          final backend = _Backend()..timeoutNext = true;
          final service = makeService(backend);
          await service.start();
          await service.refreshCatalog();
          await service.recordSuccess(
            sessionId: newSessionId(),
            mode: KioskMode.keychain,
            quantity: 1,
          );
          await service.synchronize();
        },
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => lines.add(line),
        ),
      );
      expect(lines.join(), isNot(contains('fixture-only-key')));
    },
  );
}
