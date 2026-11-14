import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photocafe_windows/features/sales/domain/sales_models.dart';
import 'package:photocafe_windows/features/sales/domain/sales_service.dart';

class SalesSyncPanel extends ConsumerStatefulWidget {
  const SalesSyncPanel({super.key});

  @override
  ConsumerState<SalesSyncPanel> createState() => _SalesSyncPanelState();
}

class _SalesSyncPanelState extends ConsumerState<SalesSyncPanel> {
  bool _busy = false;
  bool _refreshing = false;
  String? _feedback;
  bool _feedbackIsError = false;

  Future<void> _run({required bool refresh}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _refreshing = refresh;
      _feedback = null;
      _feedbackIsError = false;
    });
    final service = ref.read(salesServiceProvider);
    var message = '';
    var failed = false;
    try {
      if (refresh) {
        await service.refreshCatalog();
        final diagnostics = service.diagnostics;
        failed =
            diagnostics.connection != SalesConnection.ready ||
            diagnostics.storageUnavailable ||
            diagnostics.issues.any(
              (issue) => issue.failure == SalesFailure.invalidCatalog,
            );
        message = failed
            ? 'The price catalog could not be refreshed. Review the status below.'
            : 'Catalog check finished. The latest available catalog is shown below.';
      } else {
        await service.retryRetainedFailures();
        await service.synchronize();
        failed = service.diagnostics.storageUnavailable;
        message = failed
            ? 'Local storage needs attention. Keep this application open and contact your administrator.'
            : 'Retry requested. Check the remaining records below for items needing review.';
      }
    } catch (_) {
      failed = true;
      message =
          'The request could not be completed. Check the connection and try again.';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _feedback = message;
      _feedbackIsError = failed;
    });
  }

  @override
  Widget build(BuildContext context) {
    final service = ref.watch(salesServiceProvider);
    final diagnostics = service.diagnostics;
    final theme = Theme.of(context);
    final configured =
        diagnostics.connection != SalesConnection.unconfigured &&
        diagnostics.connection != SalesConnection.invalidConfiguration;
    final status = switch (diagnostics.connection) {
      SalesConnection.unconfigured => 'Sales sync is not configured',
      SalesConnection.invalidConfiguration => 'Station setup needs attention',
      SalesConnection.ready => 'Ready to sync',
      SalesConnection.offline => 'Connection unavailable',
      SalesConnection.needsAttention => 'Sales sync needs staff review',
    };
    final explanation = switch (diagnostics.connection) {
      SalesConnection.unconfigured || SalesConnection.invalidConfiguration =>
        'Ask your administrator to configure sales access for this station.',
      SalesConnection.offline =>
        'Check the network connection. Pending records are retained for another attempt.',
      SalesConnection.needsAttention =>
        'Review the retained records and station access before retrying.',
      SalesConnection.ready =>
        diagnostics.pendingCount == 0
            ? 'No session records are currently pending delivery.'
            : 'Session records are waiting for delivery to the backoffice.',
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              Icons.sync_rounded,
              size: 32,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Text(
                'Sales sync',
                style: theme.textTheme.headlineMedium?.copyWith(
                  fontSize: 28,
                  fontWeight: FontWeight.bold,
                  color: const Color(0xFF740000),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 24),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: theme.colorScheme.outline.withValues(alpha: .5),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Semantics(
                liveRegion: true,
                child: Text(
                  status,
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(explanation),
              const SizedBox(height: 20),
              Wrap(
                spacing: 32,
                runSpacing: 12,
                children: [
                  _Count(label: 'Pending', value: diagnostics.pendingCount),
                  _Count(
                    label: 'Without a price',
                    value: diagnostics.unpricedCount,
                  ),
                  _Count(
                    label: 'Failed / unreadable',
                    value: diagnostics.failedCount,
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                'Pending includes unpriced and failed session records.',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 16),
              Text(
                diagnostics.catalogGeneratedAt == null
                    ? 'Price catalog has not been downloaded.'
                    : 'Price catalog generated ${_manilaTime(diagnostics.catalogGeneratedAt!)} (Manila).',
              ),
              if (service.catalog != null) ...[
                const SizedBox(height: 4),
                Text(
                  '${service.catalog!.products.length} products in the downloaded catalog.',
                ),
              ],
              if (diagnostics.storageUnavailable) ...[
                const SizedBox(height: 12),
                Text(
                  'Local sales storage is unavailable. Some records may only be held in memory. Keep this application open and contact your administrator.',
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ],
              if (diagnostics.unpricedCount > 0) ...[
                const SizedBox(height: 12),
                const Text(
                  'Unpriced sessions are retained for staff review. Downloading current prices leaves their original price unresolved.',
                ),
              ],
              const SizedBox(height: 20),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  OutlinedButton.icon(
                    onPressed: _busy || !configured
                        ? null
                        : () => _run(refresh: true),
                    icon: _busy && _refreshing
                        ? const _BusyIcon()
                        : const Icon(Icons.refresh_rounded),
                    label: Text(
                      _busy && _refreshing
                          ? 'Refreshing prices…'
                          : 'Refresh prices',
                    ),
                  ),
                  FilledButton.icon(
                    onPressed: _busy || !configured
                        ? null
                        : () => _run(refresh: false),
                    icon: _busy && !_refreshing
                        ? const _BusyIcon()
                        : const Icon(Icons.sync_rounded),
                    label: Text(
                      _busy && !_refreshing ? 'Retrying…' : 'Retry sales sync',
                    ),
                  ),
                ],
              ),
              if (_feedback != null) ...[
                const SizedBox(height: 16),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    _feedback!,
                    style: TextStyle(
                      color: _feedbackIsError
                          ? theme.colorScheme.error
                          : theme.colorScheme.onSurface,
                    ),
                  ),
                ),
              ],
              if (diagnostics.issues.isNotEmpty) ...[
                const SizedBox(height: 16),
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: Text(
                    'Items needing review (${diagnostics.issues.length})',
                  ),
                  subtitle: const Text('Retained for administrator review.'),
                  children: [
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 280),
                      child: ListView.separated(
                        shrinkWrap: true,
                        primary: false,
                        itemCount: diagnostics.issues.length,
                        separatorBuilder: (context, index) =>
                            const Divider(height: 24),
                        itemBuilder: (context, index) =>
                            _IssueRow(issue: diagnostics.issues[index]),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _Count extends StatelessWidget {
  const _Count({required this.label, required this.value});
  final String label;
  final int value;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        '$value',
        style: Theme.of(
          context,
        ).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.bold),
      ),
      Text(label, style: Theme.of(context).textTheme.bodySmall),
    ],
  );
}

class _BusyIcon extends StatelessWidget {
  const _BusyIcon();

  @override
  Widget build(BuildContext context) => const SizedBox(
    height: 18,
    width: 18,
    child: CircularProgressIndicator(strokeWidth: 2),
  );
}

class _IssueRow extends StatelessWidget {
  const _IssueRow({required this.issue});
  final SalesRecordIssue issue;

  @override
  Widget build(BuildContext context) {
    final description = switch (issue.failure) {
      SalesFailure.unpriced =>
        'A price was unavailable when this session completed.',
      SalesFailure.unauthorized || SalesFailure.forbidden =>
        'Station access was rejected. Ask your administrator to check access.',
      SalesFailure.conflict =>
        'The backoffice has different details for this session. Administrator review is required.',
      SalesFailure.rejected =>
        'The backoffice could not accept this record. Administrator review is required.',
      SalesFailure.malformedRecord =>
        'A saved record could not be read. It is retained for administrator review.',
      SalesFailure.storageUnavailable => 'Local sales storage needs attention.',
      SalesFailure.invalidCatalog =>
        'A price catalog could not be read. Refresh prices and ask your administrator to review saved files.',
    };
    final product = switch (issue.productCode) {
      SalesProductCode.photostrip => 'Photostrip',
      SalesProductCode.photobox => 'Photobox',
      SalesProductCode.keychain => 'Keychain',
      SalesProductCode.flipbook => 'Flipbook',
      null => null,
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            description,
            style: Theme.of(
              context,
            ).textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.bold),
          ),
          if (product != null)
            Text('$product · Quantity ${issue.quantity ?? "unknown"}'),
          if (issue.occurredAt != null)
            Text('${_manilaTime(issue.occurredAt!)} (Manila)'),
          if (issue.sessionId != null)
            SelectableText(
              'Session ${issue.sessionId}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
        ],
      ),
    );
  }
}

String _manilaTime(DateTime time) {
  final date = time.toUtc().add(const Duration(hours: 8));
  String two(int value) => value.toString().padLeft(2, '0');
  return '${date.year}-${two(date.month)}-${two(date.day)} ${two(date.hour)}:${two(date.minute)}';
}
