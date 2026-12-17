import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/app_strings.dart';
import '../../l10n/product_request_strings.dart';
import '../../models/product_category.dart';
import '../../services/api_http.dart';
import '../../services/product_request_client.dart';
import '../../theme/app_theme.dart';
import '../../widgets/page_header.dart';
import '../inventory/product_validators.dart';

/// Store Admin: the cashiers' product requests. Filter and search, look at the request (what the cashier
/// proposed, the photo, products that look similar), then approve — entering the AUTHORITATIVE product data
/// (name, barcode or a generated one, category, price, opening stock) — or reject with a reason.
/// Nothing the cashier or the AI wrote becomes product data without the manager's explicit entry.
class ProductRequestsPage extends StatefulWidget {
  const ProductRequestsPage({super.key, required this.api, this.onChanged});

  final ProductRequestApi api;

  /// After a decision (the shell refreshes the pending badge).
  final VoidCallback? onChanged;

  @override
  State<ProductRequestsPage> createState() => _ProductRequestsPageState();
}

class _ProductRequestsPageState extends State<ProductRequestsPage> {
  String? _status = 'PENDING';
  final _search = TextEditingController();
  List<ProductRequestSummary> _items = const [];
  int _total = 0;
  int _page = 0;
  bool _loading = true;
  String? _error;
  int? _selected;
  int _loadSeq = 0;

  static const _pageSize = 20;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load({int page = 0}) async {
    final seq = ++_loadSeq;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final p = await widget.api.store(
        status: _status,
        query: _search.text.trim(),
        page: page,
        size: _pageSize,
      );
      // an older answer never overwrites a newer one
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _items = p.items;
        _total = p.total;
        _page = p.page;
        _loading = false;
      });
    } on ApiException catch (e) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _loading = false;
        _error = ProductRequestStrings.of(context).error(e.code);
      });
    }
  }

  void _decided() {
    widget.onChanged?.call();
    _load(page: _page);
  }

  Widget _filters(ProductRequestStrings t) => Wrap(
    spacing: AppSpacing.sm,
    runSpacing: AppSpacing.sm,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      for (final s in const [
        null,
        'PENDING',
        'APPROVED',
        'REJECTED',
        'CANCELED',
      ])
        ChoiceChip(
          key: Key('requestFilter_${s ?? 'ALL'}'),
          label: Text(s == null ? t.all : t.shortStatus(s)),
          selected: _status == s,
          onSelected: (_) {
            setState(() {
              _status = s;
              _selected = null;
            });
            _load();
          },
        ),
      SizedBox(
        width: 260,
        child: TextField(
          key: const Key('requestSearch'),
          controller: _search,
          maxLength: 60,
          decoration: InputDecoration(
            counterText: '',
            isDense: true,
            prefixIcon: const Icon(Icons.search_rounded),
            hintText: t.search,
          ),
          onSubmitted: (_) => _load(),
        ),
      ),
      IconButton(
        key: const Key('requestsRefresh'),
        tooltip: t.refresh,
        onPressed: _loading ? null : () => _load(page: _page),
        icon: const Icon(Icons.refresh_rounded),
      ),
    ],
  );

  Widget _list(ProductRequestStrings t, {required bool wide}) {
    if (_loading && _items.isEmpty) {
      return Center(child: Text(t.loading, key: const Key('requestsLoading')));
    }
    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _error!,
              key: const Key('requestsError'),
              style: const TextStyle(color: AppColors.danger),
            ),
            TextButton(onPressed: _load, child: Text(t.retry)),
          ],
        ),
      );
    }
    if (_items.isEmpty) {
      return Center(
        child: Text(
          _status == null && _search.text.isEmpty ? t.empty : t.emptyFiltered,
          key: const Key('requestsEmpty'),
        ),
      );
    }
    return ListView(
      key: const Key('requestsList'),
      children: [
        for (final r in _items)
          Card(
            key: Key('requestRow_${r.requestId}'),
            color: _selected == r.requestId ? AppColors.infoSoft : null,
            child: ListTile(
              onTap: () {
                if (wide) {
                  setState(() => _selected = r.requestId);
                } else {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => Scaffold(
                        appBar: AppBar(title: Text(t.requestsTitle)),
                        body: RequestReviewPanel(
                          api: widget.api,
                          requestId: r.requestId,
                          onDecided: _decided,
                        ),
                      ),
                    ),
                  );
                }
              },
              leading: Icon(
                r.hasImage ? Icons.image_outlined : Icons.text_snippet_outlined,
              ),
              title: Text(
                t.iso(r.suggestedName),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                [
                  t.shortStatus(r.status),
                  if (r.requestedByName != null) t.iso(r.requestedByName!),
                  if (r.barcode != null) t.iso(r.barcode!),
                  t.iso(r.createdAt.replaceFirst('T', ' ')),
                ].join(' · '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        if (_total > _pageSize)
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                key: const Key('requestsPrev'),
                onPressed: _page > 0 && !_loading
                    ? () => _load(page: _page - 1)
                    : null,
                icon: const Icon(Icons.chevron_left_rounded),
              ),
              Text('${_page + 1} / ${((_total + _pageSize - 1) ~/ _pageSize)}'),
              IconButton(
                key: const Key('requestsNext'),
                onPressed: (_page + 1) * _pageSize < _total && !_loading
                    ? () => _load(page: _page + 1)
                    : null,
                icon: const Icon(Icons.chevron_right_rounded),
              ),
            ],
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = ProductRequestStrings.of(context);
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.lg),
      child: LayoutBuilder(
        builder: (context, c) {
          final wide = c.maxWidth >= 900;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              PageHeader(title: t.requestsTitle, description: t.similarNote),
              const SizedBox(height: AppSpacing.md),
              _filters(t),
              const SizedBox(height: AppSpacing.md),
              Expanded(
                child: wide
                    ? Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SizedBox(width: 380, child: _list(t, wide: true)),
                          const SizedBox(width: AppSpacing.md),
                          Expanded(
                            child: _selected == null
                                ? Center(
                                    child: Text(
                                      t.selectRequest,
                                      key: const Key('requestSelectHint'),
                                    ),
                                  )
                                : RequestReviewPanel(
                                    key: ValueKey(_selected),
                                    api: widget.api,
                                    requestId: _selected!,
                                    onDecided: _decided,
                                  ),
                          ),
                        ],
                      )
                    : _list(t, wide: false),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// One request: what was proposed, the photo, warnings, and the manager's decision.
class RequestReviewPanel extends StatefulWidget {
  const RequestReviewPanel({
    super.key,
    required this.api,
    required this.requestId,
    required this.onDecided,
  });

  final ProductRequestApi api;
  final int requestId;
  final VoidCallback onDecided;

  @override
  State<RequestReviewPanel> createState() => _RequestReviewPanelState();
}

class _RequestReviewPanelState extends State<RequestReviewPanel> {
  ProductRequestDetail? _d;
  Uint8List? _photo;
  String? _error;
  // kept as a lookup, not a fixed text, so a language switch also changes the message
  String Function(ProductRequestStrings)? _info;
  bool _busy = false;

  final _form = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _barcode = TextEditingController();
  final _price = TextEditingController();
  final _cost = TextEditingController();
  final _qty = TextEditingController(text: '0');
  final _min = TextEditingController(text: '0');
  final _supplier = TextEditingController();
  ProductCategory? _category;
  bool _generate = false;
  bool _usePhoto = false;
  Map<String, String> _fieldErrors = const {};

  @override
  void initState() {
    super.initState();
    _load(fillForm: true);
  }

  @override
  void dispose() {
    for (final c in [_name, _barcode, _price, _cost, _qty, _min, _supplier]) {
      c.dispose();
    }
    super.dispose();
  }

  /// [keepError]: after a refused decision the reason stays visible next to the reloaded, real state.
  Future<void> _load({bool fillForm = false, bool keepError = false}) async {
    try {
      final d = await widget.api.detail(widget.requestId);
      Uint8List? photo;
      if (d.request.hasImage) {
        try {
          photo = await widget.api.image(widget.requestId);
        } catch (_) {
          photo = null;
        }
      }
      if (!mounted) return;
      setState(() {
        _d = d;
        _photo = photo;
        if (!keepError) _error = null;
        if (fillForm) {
          final n = d.request.suggestedName;
          _name.text = n.length > ProductValidators.maxNameLength
              ? n.substring(0, ProductValidators.maxNameLength)
              : n;
          _barcode.text = d.request.barcode ?? '';
          _generate = d.request.barcode == null;
          _category = ProductCategory.values
              .where((c) => c.name == d.suggestedCategory)
              .firstOrNull;
        }
      });
    } on ApiException catch (e) {
      if (mounted) {
        setState(
          () => _error = ProductRequestStrings.of(context).error(e.code),
        );
      }
    }
  }

  /// A decision was refused because the request changed or was decided meanwhile: reload and say so.
  Future<void> _refused(ApiException e) async {
    final t = ProductRequestStrings.of(context);
    setState(() {
      _busy = false;
      _info = null;
      _error = t.error(e.code);
      _fieldErrors = e.fieldErrors;
    });
    if (e.code == 'PRODUCT_REQUEST_CHANGED' ||
        e.code == 'PRODUCT_REQUEST_ALREADY_DECIDED' ||
        e.code == 'PRODUCT_ALREADY_EXISTS') {
      await _load(keepError: true);
      widget.onDecided();
    }
  }

  Future<void> _approve() async {
    final t = ProductRequestStrings.of(context);
    final d = _d;
    if (d == null || _busy) return;
    setState(() => _fieldErrors = const {});
    if (!(_form.currentState?.validate() ?? false)) return;
    final price = double.parse(_price.text.trim());
    final qty = int.parse(_qty.text.trim());
    final barcodeText = _generate ? '—' : _barcode.text.trim();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('approveReviewDialog'),
        title: Text(t.finalReviewTitle),
        content: Text(
          t.finalReview(
            _name.text.trim(),
            _generate ? t.generated : barcodeText,
            price.toStringAsFixed(2),
            qty,
          ),
        ),
        actions: [
          TextButton(
            key: const Key('approveReviewCancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(t.cancel),
          ),
          FilledButton(
            key: const Key('approveReviewConfirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(t.approve),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.approve(
        d.request.requestId,
        ProductRequestApproval(
          version: d.request.version,
          name: _name.text.trim(),
          barcode: _generate ? null : _barcode.text.trim(),
          generateBarcode: _generate,
          category: _category!.name,
          sellingPrice: price,
          costPrice: _cost.text.trim().isEmpty
              ? null
              : double.parse(_cost.text.trim()),
          openingQuantity: qty,
          minStock: int.parse(_min.text.trim()),
          supplierName: _supplier.text.trim(),
          useRequestPhoto: _usePhoto && d.request.hasImage,
        ),
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _info = (s) => s.approvedDone;
      });
      await _load();
      widget.onDecided();
    } on ApiException catch (e) {
      if (mounted) await _refused(e);
    }
  }

  Future<void> _reject() async {
    final d = _d;
    if (d == null || _busy) return;
    final reason = await showDialog<String>(
      context: context,
      builder: (_) => const _RejectDialog(),
    );
    if (reason == null || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.reject(d.request.requestId, d.request.version, reason);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _info = (s) => s.rejectedDone;
      });
      await _load();
      widget.onDecided();
    } on ApiException catch (e) {
      if (mounted) await _refused(e);
    }
  }

  Widget _kv(String k, String? v) => v == null || v.trim().isEmpty
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: '$k: ',
                  style: const TextStyle(color: AppColors.textSecondary),
                ),
                TextSpan(text: '\u2068$v\u2069'),
              ],
            ),
          ),
        );

  @override
  Widget build(BuildContext context) {
    final t = ProductRequestStrings.of(context);
    final s = AppStrings.of(context);
    final v = ProductValidators(s);
    final d = _d;
    if (d == null) {
      return Center(
        child: _error == null
            ? Text(t.loading)
            : Text(
                _error!,
                key: const Key('reviewError'),
                style: const TextStyle(color: AppColors.danger),
              ),
      );
    }
    final r = d.request;
    return Form(
      key: _form,
      // every field is built (not a lazy list): validation must see the fields scrolled out of view too
      child: SingleChildScrollView(
        key: const Key('requestReview'),
        padding: const EdgeInsets.all(AppSpacing.sm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              t.iso(r.suggestedName),
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            ),
            Text(t.status(r.status), key: Key('reviewStatus_${r.status}')),
            if (_info != null)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.sm),
                child: Text(
                  _info!(t),
                  key: const Key('reviewInfo'),
                  style: const TextStyle(color: AppColors.success),
                ),
              ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.sm),
                child: Text(
                  _error!,
                  key: const Key('reviewError'),
                  style: const TextStyle(color: AppColors.danger),
                ),
              ),
            const SizedBox(height: AppSpacing.md),
            // ── what the cashier proposed ──
            Card(
              key: const Key('reviewProposed'),
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.md),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t.proposed,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    _kv(t.requestedBy, r.requestedByName),
                    _kv(
                      t.source(r.source),
                      t.iso(r.createdAt.replaceFirst('T', ' ')),
                    ),
                    _kv(t.name, r.suggestedName),
                    _kv(t.nameEn, r.suggestedNameEn),
                    _kv(t.brand, r.suggestedBrand),
                    _kv(t.size, r.suggestedSize),
                    _kv(t.flavor, d.suggestedFlavor),
                    _kv(t.barcode, r.barcode),
                    _kv(t.note, d.note),
                    const SizedBox(height: AppSpacing.sm),
                    if (_photo != null) ...[
                      ClipRRect(
                        borderRadius: BorderRadius.circular(
                          AppSpacing.radiusMd,
                        ),
                        child: Image.memory(
                          _photo!,
                          key: const Key('reviewPhoto'),
                          height: 220,
                          fit: BoxFit.contain,
                        ),
                      ),
                      Text(
                        t.photoPrivacy,
                        style: const TextStyle(
                          color: AppColors.textMuted,
                          fontSize: 12,
                        ),
                      ),
                    ] else
                      Text(
                        t.noPhotoAttached,
                        style: const TextStyle(color: AppColors.textMuted),
                      ),
                  ],
                ),
              ),
            ),
            // ── warnings ──
            if (r.isPending && d.sameBarcodeProducts.isNotEmpty)
              Card(
                key: const Key('reviewSameBarcode'),
                color: AppColors.warningSoft,
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t.sameBarcodeTitle,
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      for (final p in d.sameBarcodeProducts)
                        Text('${t.iso(p.name)} · ${t.iso(p.barcode ?? '')}'),
                    ],
                  ),
                ),
              ),
            if (r.isPending)
              Card(
                key: const Key('reviewSimilar'),
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t.similarTitle,
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      Text(
                        t.similarNote,
                        style: const TextStyle(
                          color: AppColors.textMuted,
                          fontSize: 12,
                        ),
                      ),
                      if (d.similarProducts.isEmpty)
                        Text(t.noSimilar, key: const Key('reviewNoSimilar')),
                      for (final p in d.similarProducts)
                        ListTile(
                          key: Key('reviewSimilar_${p.productId}'),
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(
                            p.level == 'STRONG'
                                ? Icons.warning_amber_rounded
                                : Icons.info_outline_rounded,
                            color: p.level == 'STRONG'
                                ? AppColors.warning
                                : AppColors.textMuted,
                          ),
                          title: Text(t.iso(p.name)),
                          subtitle: Text(
                            [
                              if (p.barcode != null) t.iso(p.barcode!),
                              ...p.reasons.map(t.iso),
                              ...p.conflicts.map((c) => '≠ ${t.iso(c)}'),
                            ].join(' · '),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            // ── the decision ──
            if (r.isPending) ...[
              const SizedBox(height: AppSpacing.md),
              Text(
                t.authoritative,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: AppSpacing.sm),
              TextFormField(
                key: const Key('approveName'),
                controller: _name,
                decoration: InputDecoration(
                  labelText: s.fieldName,
                  errorText: _fieldErrors['name'],
                ),
                validator: v.name,
              ),
              CheckboxListTile(
                key: const Key('approveGenerate'),
                contentPadding: EdgeInsets.zero,
                value: _generate,
                title: Text(t.generateBarcode),
                onChanged: _busy
                    ? null
                    : (x) => setState(() => _generate = x ?? false),
              ),
              if (!_generate)
                TextFormField(
                  key: const Key('approveBarcode'),
                  controller: _barcode,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  decoration: InputDecoration(
                    labelText: s.fieldBarcode,
                    errorText: _fieldErrors['barcode'],
                  ),
                  validator: (x) =>
                      RegExp(r'^\d{8,14}$').hasMatch((x ?? '').trim())
                      ? null
                      : t.barcodeInvalid,
                ),
              const SizedBox(height: AppSpacing.sm),
              DropdownButtonFormField<ProductCategory>(
                key: const Key('approveCategory'),
                initialValue: _category,
                isExpanded:
                    true, // long (Arabic) category names on a narrow window
                decoration: InputDecoration(
                  labelText: s.fieldCategory,
                  errorText: _fieldErrors['category'],
                ),
                items: [
                  for (final c in ProductCategory.values)
                    DropdownMenuItem(
                      value: c,
                      child: Text(c.label(arabic: t.isArabic)),
                    ),
                ],
                onChanged: _busy ? null : (c) => setState(() => _category = c),
                validator: v.category,
              ),
              const SizedBox(height: AppSpacing.sm),
              TextFormField(
                key: const Key('approvePrice'),
                controller: _price,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  labelText: s.fieldPrice,
                  errorText: _fieldErrors['sellingPrice'],
                ),
                validator: v.price,
              ),
              const SizedBox(height: AppSpacing.sm),
              TextFormField(
                key: const Key('approveCost'),
                controller: _cost,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  labelText: s.fieldCostPrice,
                  errorText: _fieldErrors['costPrice'],
                ),
                validator: v.costPrice,
              ),
              const SizedBox(height: AppSpacing.sm),
              TextFormField(
                key: const Key('approveQty'),
                controller: _qty,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText: t.openingQty,
                  errorText: _fieldErrors['quantity'],
                ),
                validator: v.wholeNumber,
              ),
              const SizedBox(height: AppSpacing.sm),
              TextFormField(
                key: const Key('approveMinStock'),
                controller: _min,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText: s.fieldMinStock,
                  errorText: _fieldErrors['minStock'],
                ),
                validator: v.wholeNumber,
              ),
              const SizedBox(height: AppSpacing.sm),
              TextFormField(
                key: const Key('approveSupplier'),
                controller: _supplier,
                decoration: InputDecoration(
                  labelText: s.fieldSupplier,
                  errorText: _fieldErrors['supplierName'],
                ),
                validator: v.supplier,
              ),
              if (r.hasImage)
                SwitchListTile(
                  key: const Key('approveUsePhoto'),
                  contentPadding: EdgeInsets.zero,
                  value: _usePhoto,
                  title: Text(t.useRequestPhoto),
                  onChanged: _busy
                      ? null
                      : (x) => setState(() => _usePhoto = x),
                ),
              const SizedBox(height: AppSpacing.md),
              Wrap(
                spacing: AppSpacing.sm,
                runSpacing: AppSpacing.sm,
                children: [
                  FilledButton.icon(
                    key: const Key('approveButton'),
                    onPressed: _busy ? null : _approve,
                    icon: const Icon(Icons.check_rounded),
                    label: Text(t.approve),
                  ),
                  OutlinedButton.icon(
                    key: const Key('rejectButton'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.danger,
                    ),
                    onPressed: _busy ? null : _reject,
                    icon: const Icon(Icons.close_rounded),
                    label: Text(t.reject),
                  ),
                ],
              ),
            ] else ...[
              const SizedBox(height: AppSpacing.md),
              _kv(t.decidedBy, d.decidedByName),
              _kv(t.decided, r.decidedAt?.replaceFirst('T', ' ')),
              if (r.decisionNote != null)
                _kv(t.rejectionReason, r.decisionNote),
              if (d.product != null)
                _kv(
                  t.addedProduct,
                  '${d.product!.name} · ${d.product!.barcode ?? ''}',
                ),
            ],
            const SizedBox(height: AppSpacing.md),
            Text(
              t.history,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            for (final e in d.events)
              Text(
                '${t.event(e.action)} · ${t.iso(e.actorName)} · ${t.iso(e.createdAt.replaceFirst('T', ' '))}',
              ),
          ],
        ),
      ),
    );
  }
}

class _RejectDialog extends StatefulWidget {
  const _RejectDialog();

  @override
  State<_RejectDialog> createState() => _RejectDialogState();
}

class _RejectDialogState extends State<_RejectDialog> {
  final _ctl = TextEditingController();
  final _form = GlobalKey<FormState>();

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = ProductRequestStrings.of(context);
    return AlertDialog(
      key: const Key('rejectDialog'),
      title: Text(t.rejectTitle),
      content: Form(
        key: _form,
        child: TextFormField(
          key: const Key('rejectReason'),
          controller: _ctl,
          autofocus: true,
          maxLines: 3,
          maxLength: 300,
          decoration: InputDecoration(labelText: t.rejectReasonLabel),
          validator: (v) {
            final s = (v ?? '').trim();
            return s.length < 3 || s.length > 300
                ? t.error('REJECTION_REASON_REQUIRED')
                : null;
          },
        ),
      ),
      actions: [
        TextButton(
          key: const Key('rejectCancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: Text(t.cancel),
        ),
        FilledButton(
          key: const Key('rejectConfirm'),
          style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
          onPressed: () {
            if (_form.currentState?.validate() ?? false) {
              Navigator.of(context).pop(_ctl.text.trim());
            }
          },
          child: Text(t.reject),
        ),
      ],
    );
  }
}
