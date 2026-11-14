import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:photocafe_windows/core/identifiers/session_id.dart';
import 'package:photocafe_windows/features/frame_catalog/domain/frame_catalog_models.dart';
import 'package:photocafe_windows/features/sales/domain/sales_models.dart';

enum SalesConnection {
  unconfigured,
  invalidConfiguration,
  ready,
  offline,
  needsAttention,
}

enum SalesFailure {
  unpriced,
  unauthorized,
  forbidden,
  conflict,
  rejected,
  malformedRecord,
  storageUnavailable,
  invalidCatalog,
}

class SalesRecordIssue {
  const SalesRecordIssue(
    this.sessionId,
    this.failure, {
    this.productCode,
    this.quantity,
    this.occurredAt,
  });
  final String? sessionId;
  final SalesFailure failure;
  final SalesProductCode? productCode;
  final int? quantity;
  final DateTime? occurredAt;
}

/// Nonsecret status for a future staff interface.
class SalesDiagnostics {
  const SalesDiagnostics({
    required this.connection,
    required this.pendingCount,
    required this.unpricedCount,
    required this.failedCount,
    required this.storageUnavailable,
    required this.catalogGeneratedAt,
    required this.issues,
  });
  final SalesConnection connection;
  final int pendingCount;
  final int unpricedCount;
  final int failedCount;
  final bool storageUnavailable;
  final DateTime? catalogGeneratedAt;
  final List<SalesRecordIssue> issues;
}

/// Validate sales configuration without exposing its values.
class SalesConfig {
  const SalesConfig._(this._baseUri, this._apiKey, this.connection);
  final Uri? _baseUri;
  final String? _apiKey;
  final SalesConnection connection;

  factory SalesConfig.fromEnvironment(Map<String, String> environment) {
    final rawUrl = environment['PHOTOCAFE_BACKOFFICE_URL'];
    final rawKey = environment['PHOTOCAFE_KIOSK_API_KEY'];
    if (rawUrl == null ||
        rawUrl.trim().isEmpty ||
        rawKey == null ||
        rawKey.trim().isEmpty) {
      return const SalesConfig._(null, null, SalesConnection.unconfigured);
    }
    final uri = Uri.tryParse(rawUrl.trim());
    final loopback =
        uri != null &&
        const {
          'localhost',
          '127.0.0.1',
          '::1',
        }.contains(uri.host.toLowerCase());
    if (uri == null ||
        uri.host.isEmpty ||
        (uri.scheme != 'https' && !(uri.scheme == 'http' && loopback)) ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(rawKey)) {
      return const SalesConfig._(
        null,
        null,
        SalesConnection.invalidConfiguration,
      );
    }
    return SalesConfig._(uri, rawKey.trim(), SalesConnection.ready);
  }
}

final salesServiceProvider = ChangeNotifierProvider<SalesService>((ref) {
  final service = SalesService(
    directory: () async => Directory(
      p.join((await getApplicationSupportDirectory()).path, 'photocafe_sales'),
    ),
    config: SalesConfig.fromEnvironment({
      ...dotenv.env,
      ...Platform.environment,
    }),
  );
  unawaited(service.start());
  return service;
});

class _Retry {
  const _Retry(this.attempt, this.after);
  final int attempt;
  final DateTime after;
}

/// Owns immutable event files and a background, single-writer delivery worker.
class SalesService extends ChangeNotifier {
  SalesService({
    required Future<Directory> Function() directory,
    required SalesConfig config,
    Dio? dio,
    DateTime Function()? clock,
    bool automatic = true,
  }) : _directoryFactory = directory,
       _config = config,
       _clock = clock ?? DateTime.now,
       _automatic = automatic,
       _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 5),
               receiveTimeout: const Duration(seconds: 5),
               sendTimeout: const Duration(seconds: 5),
               followRedirects: false,
               validateStatus: (_) => true,
             ),
           ),
       _connection = config.connection {
    _initializing = _initialize();
  }

  final Future<Directory> Function() _directoryFactory;
  final SalesConfig _config;
  final DateTime Function() _clock;
  final bool _automatic;
  final Dio _dio;
  final Map<String, SalesEvent> _records = {};
  final Map<String, SalesEvent> _unpersisted = {};
  final Map<String, SalesEvent> _frozen = {};
  final Map<String, Future<void>> _recordCalls = {};
  final Map<String, SalesFailure> _failures = {};
  final Map<String, _Retry> _retries = {};
  final Map<String, SalesFailure> _memoryFailures = {};
  Future<void> _ioTail = Future.value();
  Future<void> _networkTail = Future.value();
  late final Future<void> _initializing;
  Future<void>? _synchronizing;
  Future<void>? _refreshing;
  Directory? _directory;
  SalesCatalog? _catalog;
  SalesCatalog? _startupCatalog;
  SalesConnection _connection;
  bool _initialized = false;
  bool _catalogLoadPending = true;
  bool _storageUnavailable = false;
  bool _invalidCatalog = false;
  int _malformedCount = 0;
  bool _disposed = false;
  Timer? _timer;
  DateTime? _nextCatalogRefresh;

  SalesCatalog? get catalog => _catalog;

  SalesDiagnostics get diagnostics {
    final events = <String, SalesEvent>{..._records, ..._unpersisted};
    final failures = <String, SalesFailure>{..._failures, ..._memoryFailures};
    final issues = <SalesRecordIssue>[
      for (final event in events.values)
        if (event.priceVersionId == null)
          SalesRecordIssue(
            event.sessionId,
            SalesFailure.unpriced,
            productCode: event.productCode,
            quantity: event.quantity,
            occurredAt: event.occurredAt,
          ),
      for (final entry in failures.entries)
        SalesRecordIssue(
          entry.key,
          entry.value,
          productCode: events[entry.key]?.productCode,
          quantity: events[entry.key]?.quantity,
          occurredAt: events[entry.key]?.occurredAt,
        ),
      for (var i = 0; i < _malformedCount; i++)
        const SalesRecordIssue(null, SalesFailure.malformedRecord),
      if (_storageUnavailable)
        const SalesRecordIssue(null, SalesFailure.storageUnavailable),
      if (_invalidCatalog)
        const SalesRecordIssue(null, SalesFailure.invalidCatalog),
    ];
    return SalesDiagnostics(
      connection: _connection,
      pendingCount: events.length,
      unpricedCount: events.values
          .where((e) => e.priceVersionId == null)
          .length,
      failedCount: failures.length + _malformedCount,
      storageUnavailable: _storageUnavailable,
      catalogGeneratedAt: _catalog?.generatedAt,
      issues: List.unmodifiable(issues),
    );
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  Future<void> start() async {
    await _initializing;
    _schedule(Duration.zero);
  }

  Future<Directory> _ensureDirectory() async {
    final directory = _directory ?? await _directoryFactory();
    await directory.create(recursive: true);
    await Directory(p.join(directory.path, 'outbox')).create(recursive: true);
    _directory = directory;
    return directory;
  }

  Future<T> _withStoreLock<T>(
    Future<T> Function(Directory directory) work,
  ) async {
    final previous = _ioTail;
    final complete = Completer<void>();
    _ioTail = complete.future;
    await previous;
    RandomAccessFile? lock;
    var locked = false;
    try {
      final directory = await _ensureDirectory();
      lock = await File(
        p.join(directory.path, 'store.lock'),
      ).open(mode: FileMode.append);
      await lock.lock(FileLock.exclusive);
      locked = true;
      return await work(directory);
    } finally {
      try {
        if (locked) await lock!.unlock();
      } finally {
        try {
          await lock?.close();
        } finally {
          complete.complete();
        }
      }
    }
  }

  Future<T> _withNetworkLock<T>(Future<T> Function() request) async {
    final previous = _networkTail;
    final complete = Completer<void>();
    _networkTail = complete.future;
    await previous;
    try {
      return await request();
    } finally {
      complete.complete();
    }
  }

  Future<void> _initialize() async {
    try {
      await _withStoreLock((directory) async {
        _catalog = await _readCatalog(directory);
        _catalogLoadPending = false;
        _startupCatalog = _catalog;
        await _scanOutbox(directory, recover: true);
      });
    } catch (_) {
      _storageUnavailable = true;
    } finally {
      _initialized = true;
      _changed();
    }
  }

  Future<SalesCatalog?> _readCatalog(Directory directory) async {
    var invalid = false;
    for (final name in ['catalog.json', 'catalog.backup.json']) {
      final file = File(p.join(directory.path, name));
      if (!await file.exists()) continue;
      try {
        final result = SalesCatalog.parse(
          jsonDecode(await file.readAsString()),
        );
        _invalidCatalog = invalid;
        return result;
      } on FormatException {
        invalid = true;
      }
    }
    _invalidCatalog = invalid;
    return null;
  }

  Future<void> _scanOutbox(Directory directory, {bool recover = false}) async {
    final outbox = Directory(p.join(directory.path, 'outbox'));
    final records = <String, SalesEvent>{};
    final failures = <String, SalesFailure>{};
    final incompleteFailures = <String>{};
    var malformed = 0;
    final entries = await outbox.list(followLinks: false).toList();
    if (recover) {
      final files = entries.whereType<File>().toList()
        ..sort((a, b) {
          final aFailure = a.path.endsWith('.failure-pending') ? 1 : 0;
          final bFailure = b.path.endsWith('.failure-pending') ? 1 : 0;
          return aFailure.compareTo(bFailure);
        });
      for (final entry in files) {
        if (entry.path.endsWith('.failure-pending')) {
          final name = p.basename(entry.path);
          final id = name.substring(0, name.length - '.failure-pending'.length);
          try {
            final issueName = (await entry.readAsString()).trim();
            if (!isUuid(id) ||
                !SalesFailure.values.any((issue) => issue.name == issueName) ||
                !await File(p.join(outbox.path, '$id.json')).exists()) {
              throw const FormatException();
            }
            final target = File(p.join(outbox.path, '$id.failure'));
            if (!await target.exists()) {
              await entry.rename(target.path);
            } else if ((await target.readAsString()).trim() == issueName) {
              await entry.delete();
            } else {
              throw const FormatException();
            }
          } catch (_) {
            malformed++;
            if (isUuid(id)) incompleteFailures.add(id);
          }
          continue;
        }
        if (!entry.path.endsWith('.pending')) continue;
        try {
          final event = SalesEvent.parse(
            jsonDecode(await entry.readAsString()),
          );
          final target = File(p.join(outbox.path, '${event.sessionId}.json'));
          if (!await target.exists()) {
            await entry.rename(target.path);
          } else {
            final existing = SalesEvent.parse(
              jsonDecode(await target.readAsString()),
            );
            if (jsonEncode(existing.toJson()) == jsonEncode(event.toJson())) {
              await entry.delete();
            } else {
              malformed++;
            }
          }
        } catch (_) {
          malformed++;
        }
      }
    }
    await for (final entry in outbox.list(followLinks: false)) {
      if (entry is! File || !entry.path.endsWith('.json')) continue;
      try {
        final event = SalesEvent.parse(jsonDecode(await entry.readAsString()));
        if (p.basename(entry.path) != '${event.sessionId}.json') {
          throw const FormatException();
        }
        records[event.sessionId] = event;
        final issue = File(p.join(outbox.path, '${event.sessionId}.failure'));
        if (await issue.exists()) {
          final name = (await issue.readAsString()).trim();
          final matching = SalesFailure.values.where(
            (value) => value.name == name,
          );
          failures[event.sessionId] = matching.length == 1
              ? matching.single
              : SalesFailure.malformedRecord;
        } else if (incompleteFailures.contains(event.sessionId)) {
          // An interrupted failure marker cannot safely be treated as a
          // transient error: retain its event until staff can inspect it.
          failures[event.sessionId] = SalesFailure.malformedRecord;
        }
      } catch (_) {
        malformed++;
      }
    }
    _records
      ..clear()
      ..addAll(records);
    _failures
      ..clear()
      ..addAll(failures);
    _malformedCount = malformed;
    _changed();
  }

  /// First success wins, including simultaneous callbacks and later retries.
  Future<void> recordSuccess({
    required String sessionId,
    required KioskMode mode,
    required int quantity,
  }) {
    if (!isUuid(sessionId) || quantity < 1 || quantity > 10) {
      throw ArgumentError('Invalid sale identity or quantity.');
    }
    final wasInitialized = _initialized;
    final availableAtSuccess = _catalog;
    final occurredAt = DateTime.fromMillisecondsSinceEpoch(
      _clock().toUtc().millisecondsSinceEpoch,
      isUtc: true,
    );
    final call = _recordCalls.putIfAbsent(sessionId, () async {
      await _initializing;
      final code = salesProductForMode(mode);
      final knownCatalog = wasInitialized
          ? availableAtSuccess
          : _startupCatalog;
      final event = _frozen.putIfAbsent(
        sessionId,
        () =>
            _records[sessionId] ??
            _unpersisted[sessionId] ??
            SalesEvent(
              sessionId: sessionId,
              productCode: code,
              priceVersionId: knownCatalog?.products[code]?.priceVersionId,
              quantity: quantity,
              occurredAt: occurredAt,
            ),
      );
      _unpersisted[sessionId] = event;
      _changed();
      try {
        await _persistEvent(event);
      } catch (_) {
        _storageUnavailable = true;
        _changed();
      }
      _schedule(Duration.zero);
    });
    // A kiosk has one active customer session; keep recent identities bounded.
    while (_recordCalls.length > 128) {
      final oldest = _recordCalls.keys.first;
      _recordCalls.remove(oldest);
      _frozen.remove(oldest);
    }
    return call;
  }

  Future<void> _persistEvent(SalesEvent event) async {
    await _withStoreLock((directory) async {
      final outbox = Directory(p.join(directory.path, 'outbox'));
      final target = File(p.join(outbox.path, '${event.sessionId}.json'));
      if (await target.exists()) {
        final existing = SalesEvent.parse(
          jsonDecode(await target.readAsString()),
        );
        if (jsonEncode(existing.toJson()) != jsonEncode(event.toJson())) {
          _memoryFailures[event.sessionId] = SalesFailure.conflict;
          return;
        }
      } else {
        final temporary = File(
          p.join(outbox.path, '${newSessionId()}.pending'),
        );
        await temporary.writeAsString(jsonEncode(event.toJson()), flush: true);
        await temporary.rename(target.path);
      }
      _records[event.sessionId] = event;
      _unpersisted.remove(event.sessionId);
      if (_unpersisted.isEmpty) _storageUnavailable = false;
      _changed();
    });
  }

  Future<void> refreshCatalog() {
    if (_refreshing != null) return _refreshing!;
    final future = _refreshCatalog().whenComplete(() => _refreshing = null);
    _refreshing = future;
    return future;
  }

  Options get _requestOptions => Options(
    headers: {'Authorization': 'Bearer ${_config._apiKey!}'},
    followRedirects: false,
    validateStatus: (_) => true,
    // Decode ourselves so a proxy's HTML or malformed JSON 200 is retained as
    // a rejected acknowledgement instead of being mistaken for a timeout.
    responseType: ResponseType.plain,
  );

  Object? _decodeJson(Object? data) => data is String ? jsonDecode(data) : data;

  Future<void> _refreshCatalog() async {
    await _initializing;
    if (_config._baseUri == null || _config._apiKey == null) return;
    try {
      final response = await _withNetworkLock(
        () => _dio.getUri<Object?>(
          _config._baseUri.resolve('/api/kiosk/catalog'),
          options: _requestOptions,
        ),
      );
      if (response.statusCode != 200) {
        _connection = _connectionForStatus(response.statusCode);
        _changed();
        return;
      }
      final next = SalesCatalog.parse(_decodeJson(response.data));
      await _withStoreLock((directory) async {
        final target = File(p.join(directory.path, 'catalog.json'));
        final temporary = File(
          p.join(directory.path, 'catalog-${newSessionId()}.pending'),
        );
        await temporary.writeAsString(jsonEncode(next.toJson()), flush: true);
        if (await target.exists()) {
          try {
            SalesCatalog.parse(jsonDecode(await target.readAsString()));
            await target.copy(p.join(directory.path, 'catalog.backup.json'));
          } on FormatException {
            await target.copy(
              p.join(directory.path, 'catalog-corrupt-${newSessionId()}.json'),
            );
          }
        }
        try {
          await temporary.rename(target.path);
        } catch (_) {
          final backup = File(p.join(directory.path, 'catalog.backup.json'));
          if (!await target.exists() && await backup.exists()) {
            await backup.copy(target.path);
          }
          rethrow;
        }
      });
      _catalog = next;
      _catalogLoadPending = false;
      _invalidCatalog = false;
      _connection = SalesConnection.ready;
      if (_unpersisted.isEmpty) _storageUnavailable = false;
    } on FormatException {
      _invalidCatalog = true;
      _connection = SalesConnection.needsAttention;
    } on DioException {
      _connection = SalesConnection.offline;
    } catch (_) {
      _storageUnavailable = true;
    }
    _changed();
  }

  SalesConnection _connectionForStatus(int? status) {
    if (status == 401 ||
        status == 403 ||
        status == 409 ||
        (status != null &&
            status >= 400 &&
            status < 500 &&
            status != 408 &&
            status != 429)) {
      return SalesConnection.needsAttention;
    }
    return SalesConnection.offline;
  }

  void _schedule(Duration delay) {
    if (!_automatic || _disposed) return;
    if (_timer != null && delay != Duration.zero) return;
    _timer?.cancel();
    _timer = Timer(delay, () {
      _timer = null;
      unawaited(synchronize());
    });
  }

  Future<void> synchronize() {
    if (_synchronizing != null) return _synchronizing!;
    final future = _synchronize().whenComplete(() {
      _synchronizing = null;
      _schedule(const Duration(seconds: 30));
    });
    _synchronizing = future;
    return future;
  }

  Future<void> _synchronize() async {
    await _initializing;
    RandomAccessFile? worker;
    var locked = false;
    try {
      final directory = await _ensureDirectory();
      worker = await File(
        p.join(directory.path, 'worker.lock'),
      ).open(mode: FileMode.append);
      await worker.lock(FileLock.exclusive);
      locked = true;
      for (final event in _unpersisted.values.toList()) {
        await _persistEvent(event);
      }
      await _withStoreLock((directory) async {
        if (_catalogLoadPending) {
          _catalog = await _readCatalog(directory);
          _catalogLoadPending = false;
        }
        await _scanOutbox(directory, recover: true);
        if (_unpersisted.isEmpty && _memoryFailures.isEmpty) {
          _storageUnavailable = false;
        }
      });
      final now = _clock().toUtc();
      if (_nextCatalogRefresh == null || !now.isBefore(_nextCatalogRefresh!)) {
        _nextCatalogRefresh = now.add(const Duration(minutes: 5));
        await refreshCatalog();
      }
      if (_config._baseUri == null || _config._apiKey == null) return;
      for (final event in _records.values.toList()) {
        if (event.priceVersionId == null ||
            _failures.containsKey(event.sessionId) ||
            _memoryFailures.containsKey(event.sessionId)) {
          continue;
        }
        final retry = _retries[event.sessionId];
        if (retry != null && _clock().toUtc().isBefore(retry.after)) continue;
        if (!await _send(event)) break;
      }
    } on FileSystemException {
      // Another process may own the worker lock; try again later.
      if (worker == null || locked) _storageUnavailable = true;
    } catch (_) {
      _storageUnavailable = true;
    } finally {
      try {
        if (locked) await worker!.unlock();
      } catch (_) {
        _storageUnavailable = true;
      }
      try {
        await worker?.close();
      } catch (_) {
        _storageUnavailable = true;
      }
      _changed();
    }
  }

  Future<bool> _send(SalesEvent event) async {
    try {
      final response = await _withNetworkLock(
        () => _dio.postUri<Object?>(
          _config._baseUri!.resolve('/api/ingest/sales'),
          data: event.toJson(),
          options: _requestOptions,
        ),
      );
      final status = response.statusCode;
      Object? body;
      if (status == 200 || status == 201) {
        try {
          body = _decodeJson(response.data);
        } on FormatException {
          body = null;
        }
      }
      if ((status == 200 || status == 201) &&
          body is Map<String, Object?> &&
          body['saleId'] is String &&
          isUuid(body['saleId'] as String)) {
        await _withStoreLock((directory) async {
          final path = p.join(
            directory.path,
            'outbox',
            '${event.sessionId}.json',
          );
          final file = File(path);
          if (await file.exists()) await file.delete();
          _records.remove(event.sessionId);
          _retries.remove(event.sessionId);
        });
        _connection = SalesConnection.ready;
        _changed();
        return true;
      }
      if (status == 200 || status == 201) {
        await _retainFailure(event.sessionId, SalesFailure.rejected);
        _connection = SalesConnection.needsAttention;
        _changed();
        return true;
      }
      if (status == 408 || status == 429 || status == null || status >= 500) {
        _markTransient(event.sessionId, response.headers.value('retry-after'));
        _connection = SalesConnection.offline;
        _changed();
        return false;
      }
      final issue = status == 401
          ? SalesFailure.unauthorized
          : status == 403
          ? SalesFailure.forbidden
          : status == 409
          ? SalesFailure.conflict
          : SalesFailure.rejected;
      await _retainFailure(event.sessionId, issue);
      _connection = SalesConnection.needsAttention;
      _changed();
      return true;
    } on DioException {
      _markTransient(event.sessionId, null);
      _connection = SalesConnection.offline;
      _changed();
      return false;
    }
  }

  void _markTransient(String id, String? retryAfter) {
    final attempt = (_retries[id]?.attempt ?? 0) + 1;
    final base = min(300, 2 * (1 << min(attempt - 1, 7)));
    final jitter = Random.secure().nextInt(base ~/ 4 + 1);
    final requested = int.tryParse(retryAfter ?? '');
    final seconds = requested == null
        ? base + jitter
        : max(base + jitter, min(requested, 86400));
    _retries[id] = _Retry(
      attempt,
      _clock().toUtc().add(Duration(seconds: seconds)),
    );
  }

  Future<void> _retainFailure(String id, SalesFailure issue) async {
    _memoryFailures[id] = issue;
    try {
      await _withStoreLock((directory) async {
        final outbox = Directory(p.join(directory.path, 'outbox'));
        final temporary = File(p.join(outbox.path, '$id.failure-pending'));
        await temporary.writeAsString(issue.name, flush: true);
        await temporary.rename(p.join(outbox.path, '$id.failure'));
        _failures[id] = issue;
        _memoryFailures.remove(id);
      });
    } catch (_) {
      _storageUnavailable = true;
    }
  }

  /// Explicit staff action; unresolved prices are never filled in here.
  Future<void> retryRetainedFailures() async {
    await _initializing;
    try {
      await _withStoreLock((directory) async {
        final outbox = Directory(p.join(directory.path, 'outbox'));
        for (final id in _failures.keys.toList()) {
          final file = File(p.join(outbox.path, '$id.failure'));
          if (await file.exists()) await file.delete();
        }
        _failures.clear();
        _memoryFailures.clear();
      });
      _schedule(Duration.zero);
    } catch (_) {
      _storageUnavailable = true;
    }
    _changed();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _dio.close();
    super.dispose();
  }
}
