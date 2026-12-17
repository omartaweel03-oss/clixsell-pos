import 'package:flutter/material.dart';

import '../../l10n/product_request_strings.dart';
import '../../services/api_http.dart';
import '../../services/product_request_client.dart';
import '../../theme/app_theme.dart';

/// The cashier's own product requests: how many are waiting, the history, each request's outcome (with the
/// manager's reason when rejected), cancelling a waiting one, and finding an approved product to sell it.
class MyRequestsPage extends StatefulWidget {
  const MyRequestsPage({
    super.key,
    required this.api,
    required this.onNewRequest,
    required this.onSellProduct,
  });

  final ProductRequestApi api;

  /// Opens the request form (manual fallback); returns when it closes.
  final Future<void> Function() onNewRequest;

  /// Looks the approved product up AGAIN by its barcode (fresh price and stock) and opens the normal
  /// confirmation, which re-checks the desktop pairing and the invoice. Approval never adds it to an invoice.
  final Future<void> Function(String barcode) onSellProduct;

  @override
  State<MyRequestsPage> createState() => _MyRequestsPageState();
}

class _MyRequestsPageState extends State<MyRequestsPage> {
  List<ProductRequestSummary> _items = const [];
  int _total = 0;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final p = await widget.api.mine(size: 50);
      if (!mounted) return;
      setState(() {
        _items = p.items;
        _total = p.total;
        _loading = false;
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = ProductRequestStrings.of(context).error(e.code);
      });
    }
  }

  int get _pending => _items.where((r) => r.isPending).length;

  Future<void> _open(ProductRequestSummary r) async {
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => MyRequestDetailPage(
          api: widget.api,
          requestId: r.requestId,
          onSellProduct: widget.onSellProduct,
        ),
      ),
    );
    if (changed == true && mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final t = ProductRequestStrings.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(t.myRequests),
        actions: [
          IconButton(
            key: const Key('myRequestsRefresh'),
            tooltip: t.refresh,
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        key: const Key('myRequestsNew'),
        onPressed: () async {
          await widget.onNewRequest();
          if (mounted) await _load();
        },
        icon: const Icon(Icons.add_rounded),
        label: Text(t.newRequest),
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          key: const Key('myRequestsList'),
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.md,
            AppSpacing.md,
            AppSpacing.md,
            96,
          ),
          children: [
            if (!_loading && _error == null)
              Text(
                t.pendingCount(_pending),
                key: const Key('myRequestsCount'),
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            if (_loading)
              Padding(
                padding: const EdgeInsets.all(AppSpacing.xl),
                child: Center(
                  child: Text(t.loading, key: const Key('myRequestsLoading')),
                ),
              ),
            if (_error != null) ...[
              Text(
                _error!,
                key: const Key('myRequestsError'),
                style: const TextStyle(color: AppColors.danger),
              ),
              TextButton(onPressed: _load, child: Text(t.retry)),
            ],
            if (!_loading && _error == null && _items.isEmpty)
              Padding(
                padding: const EdgeInsets.all(AppSpacing.xl),
                child: Center(
                  child: Text(t.empty, key: const Key('myRequestsEmpty')),
                ),
              ),
            for (final r in _items)
              Card(
                key: Key('myRequest_${r.requestId}'),
                child: ListTile(
                  onTap: () => _open(r),
                  leading: _StatusIcon(r.status),
                  title: Text(
                    t.iso(r.suggestedName),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    [
                      t.status(r.status),
                      if (r.barcode != null) t.iso(r.barcode!),
                    ].join(' · '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                ),
              ),
            if (_total > _items.length)
              Padding(
                padding: const EdgeInsets.all(AppSpacing.sm),
                child: Text(
                  '${_items.length} / $_total',
                  textAlign: TextAlign.center,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _StatusIcon extends StatelessWidget {
  const _StatusIcon(this.status);
  final String status;

  @override
  Widget build(BuildContext context) => switch (status) {
    'APPROVED' => const Icon(
      Icons.check_circle_rounded,
      color: AppColors.success,
    ),
    'REJECTED' => const Icon(Icons.cancel_rounded, color: AppColors.danger),
    'CANCELED' => const Icon(
      Icons.remove_circle_outline,
      color: AppColors.textMuted,
    ),
    _ => const Icon(Icons.hourglass_top_rounded, color: AppColors.warning),
  };
}

/// One request (always reloaded from the server: no stale state).
class MyRequestDetailPage extends StatefulWidget {
  const MyRequestDetailPage({
    super.key,
    required this.api,
    required this.requestId,
    required this.onSellProduct,
  });

  final ProductRequestApi api;
  final int requestId;
  final Future<void> Function(String barcode) onSellProduct;

  @override
  State<MyRequestDetailPage> createState() => _MyRequestDetailPageState();
}

class _MyRequestDetailPageState extends State<MyRequestDetailPage> {
  ProductRequestDetail? _d;
  String? _error;
  bool _busy = false;
  bool _changed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  /// [keepError]: after a refused cancel the reason stays visible next to the reloaded, real state.
  Future<void> _load({bool keepError = false}) async {
    try {
      final d = await widget.api.detail(widget.requestId);
      if (mounted) {
        setState(() {
          _d = d;
          if (!keepError) _error = null;
        });
      }
    } on ApiException catch (e) {
      if (mounted) {
        setState(
          () => _error = ProductRequestStrings.of(context).error(e.code),
        );
      }
    }
  }

  Future<void> _cancel() async {
    final t = ProductRequestStrings.of(context);
    final d = _d;
    if (d == null || _busy) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('cancelRequestDialog'),
        title: Text(t.cancelConfirmTitle),
        content: Text(t.cancelConfirmBody),
        actions: [
          TextButton(
            key: const Key('cancelRequestKeep'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(t.keepRequest),
          ),
          FilledButton(
            key: const Key('cancelRequestConfirm'),
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(t.cancelRequest),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await widget.api.cancel(d.request.requestId, d.request.version);
      _changed = true;
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = t.error(e.code));
    }
    await _load(
      keepError: true,
    ); // decided meanwhile, or cancelled: show the real state
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final t = ProductRequestStrings.of(context);
    final d = _d;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) Navigator.of(context).pop(_changed);
      },
      child: Scaffold(
        appBar: AppBar(title: Text(t.myRequests)),
        body: d == null
            ? Center(
                child: _error == null
                    ? Text(t.loading)
                    : Text(
                        _error!,
                        key: const Key('requestDetailError'),
                        style: const TextStyle(color: AppColors.danger),
                      ),
              )
            : ListView(
                key: const Key('requestDetail'),
                padding: const EdgeInsets.all(AppSpacing.md),
                children: [
                  Text(
                    t.iso(d.request.suggestedName),
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    t.status(d.request.status),
                    key: Key('requestDetailStatus_${d.request.status}'),
                  ),
                  Text(
                    t.source(d.request.source),
                    style: const TextStyle(color: AppColors.textSecondary),
                  ),
                  if (d.request.barcode != null)
                    Text(t.iso(d.request.barcode!)),
                  if (_error != null) ...[
                    const SizedBox(height: AppSpacing.sm),
                    Text(
                      _error!,
                      key: const Key('requestDetailError'),
                      style: const TextStyle(color: AppColors.danger),
                    ),
                  ],
                  if (d.request.status == 'REJECTED' &&
                      d.request.decisionNote != null) ...[
                    const SizedBox(height: AppSpacing.md),
                    Card(
                      key: const Key('requestRejectionReason'),
                      color: AppColors.warningSoft,
                      child: ListTile(
                        title: Text(t.rejectionReason),
                        subtitle: Text(t.iso(d.request.decisionNote!)),
                      ),
                    ),
                  ],
                  if (d.request.status == 'APPROVED') ...[
                    const SizedBox(height: AppSpacing.md),
                    if (d.product != null && d.productStillExists)
                      Card(
                        key: const Key('requestApprovedProduct'),
                        child: Padding(
                          padding: const EdgeInsets.all(AppSpacing.md),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                t.addedProduct,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              Text(t.iso(d.product!.name)),
                              if (d.product!.barcode != null)
                                Text(t.iso(d.product!.barcode!)),
                              const SizedBox(height: AppSpacing.xs),
                              Text(
                                t.approvedNotASale,
                                style: const TextStyle(
                                  color: AppColors.textMuted,
                                  fontSize: 12,
                                ),
                              ),
                              if (d.product!.barcode != null)
                                Align(
                                  alignment: AlignmentDirectional.centerEnd,
                                  child: FilledButton.icon(
                                    key: const Key('requestSellApproved'),
                                    onPressed: () => widget.onSellProduct(
                                      d.product!.barcode!,
                                    ),
                                    icon: const Icon(
                                      Icons.point_of_sale_rounded,
                                    ),
                                    label: Text(t.sellApproved),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      )
                    else
                      Text(
                        t.productRemovedSince,
                        key: const Key('requestProductRemoved'),
                      ),
                  ],
                  const SizedBox(height: AppSpacing.md),
                  Text(
                    t.history,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  for (final e in d.events)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(t.event(e.action)),
                      subtitle: Text(
                        '${t.iso(e.actorName)} · ${t.iso(e.createdAt.replaceFirst('T', ' '))}',
                      ),
                    ),
                  if (d.request.isPending) ...[
                    const SizedBox(height: AppSpacing.lg),
                    OutlinedButton.icon(
                      key: const Key('requestCancel'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: AppColors.danger,
                      ),
                      onPressed: _busy ? null : _cancel,
                      icon: const Icon(Icons.close_rounded),
                      label: Text(t.cancelRequest),
                    ),
                  ],
                ],
              ),
      ),
    );
  }
}
