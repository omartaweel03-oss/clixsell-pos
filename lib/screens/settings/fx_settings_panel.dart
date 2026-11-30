import 'package:flutter/material.dart';

import '../../l10n/app_strings.dart';
import '../../l10n/fx_strings.dart';
import '../../models/fx.dart';
import '../../services/api_http.dart';
import '../../services/fx_api_client.dart';
import '../../theme/app_theme.dart';

/// V10, Store Admin: foreign cash policies (accept, daily rate mode, margin, age limit), today's rate per currency
/// (enter a manual rate, withdraw), the smallest ILS coin for change, and the recent rate history with who made each.
class FxSettingsPanel extends StatefulWidget {
  const FxSettingsPanel({super.key, required this.api});

  final FxApiClient api;

  @override
  State<FxSettingsPanel> createState() => _FxSettingsPanelState();
}

class _FxSettingsPanelState extends State<FxSettingsPanel> {
  List<FxPolicy>? _policies;
  FxRates _rates = FxRates.none;
  List<Map<String, dynamic>> _history = const [];
  int _unit = 10;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  String _describe(Object e) {
    final s = AppStrings.of(context);
    if (e is! ApiException) return e.toString();
    if (e.isNetworkError) return s.networkError;
    if (e.isForbidden) return s.notAllowed;
    return FxStrings.of(context).forCode(e.code) ??
        (e.fieldErrors.isNotEmpty ? e.fieldErrors.values.first : e.message);
  }

  Future<void> _load() async {
    try {
      final p = await widget.api.policies();
      final r = await widget.api.rates();
      final h = await widget.api.history(limit: 20);
      if (!mounted) return;
      setState(() {
        _policies = p;
        _rates = r;
        _unit = r.ilsChangeUnitMinor;
        _history = [for (final a in (h['applied'] as List? ?? const [])) a as Map<String, dynamic>];
        _error = null;
      });
    } catch (e) {
      if (mounted) setState(() => _error = _describe(e));
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _busy = true);
    try {
      await action();
      await _load();
    } catch (e) {
      if (mounted) setState(() => _error = _describe(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _editPolicy(FxPolicy p) async {
    final body = await showDialog<Map<String, dynamic>>(context: context, builder: (_) => _PolicyDialog(policy: p));
    if (body != null) await _run(() => widget.api.updatePolicy(p.currency, body));
  }

  Future<void> _manual(String currency) async {
    final f = FxStrings.of(context);
    final entered = await showDialog<(String, String)>(context: context, builder: (_) => _ManualRateDialog(currency: currency));
    if (entered == null || !mounted) return;
    await _run(() async {
      try {
        await widget.api.manualRate(currency, entered.$1, entered.$2);
      } on ApiException catch (e) {
        if (e.code != 'RATE_DEVIATION_CONFIRM' || !mounted) rethrow;
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            key: const Key('fxDeviationDialog'),
            content: Text('${f.forCode(e.code)}\n\n${e.message}'),
            actions: [
              TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: Text(AppStrings.of(ctx).cancel)),
              FilledButton(
                key: const Key('fxDeviationConfirm'),
                onPressed: () => Navigator.of(ctx).pop(true),
                child: Text(f.confirmDeviation),
              ),
            ],
          ),
        );
        if (ok == true) await widget.api.manualRate(currency, entered.$1, entered.$2, confirmDeviation: true);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final f = FxStrings.of(context);
    final policies = _policies;
    return Container(
      key: const Key('fxSettingsPanel'),
      padding: const EdgeInsets.all(AppSpacing.lg),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppSpacing.radiusMd),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.currency_exchange_rounded, color: AppColors.primary),
              const SizedBox(width: AppSpacing.sm),
              Expanded(child: Text(f.title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800))),
            ],
          ),
          const SizedBox(height: 4),
          Text(f.subtitle, style: const TextStyle(color: AppColors.textSecondary)),
          Text(f.providerNote, key: const Key('fxProviderNote'), style: const TextStyle(color: AppColors.warning, fontSize: 12)),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.sm),
              child: Text(_error!, key: const Key('fxError'), style: const TextStyle(color: AppColors.danger)),
            ),
          if (policies != null) ...[
            const SizedBox(height: AppSpacing.md),
            Row(
              children: [
                Expanded(child: Text(f.changeUnit)),
                DropdownButton<int>(
                  key: const Key('fxChangeUnit'),
                  value: _unit,
                  items: [
                    for (final u in const [1, 5, 10, 50, 100])
                      DropdownMenuItem(value: u, child: Text('${(u / 100).toStringAsFixed(2)} ILS')),
                  ],
                  onChanged: _busy
                      ? null
                      : (u) => u == null ? null : _run(() => widget.api.updateSettings(ilsChangeUnitMinor: u)),
                ),
              ],
            ),
            for (final p in policies) _currencyRow(p),
            if (_history.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.md),
              Text(f.history, style: const TextStyle(fontWeight: FontWeight.w700)),
              for (final h in _history.take(10))
                Text(
                  '${h['business_date']} · ${h['currency']} ${FxMath.ppmText((h['ils_per_unit_ppm'] as num).toInt())}'
                  ' · ${h['basis'] == 'MANUAL' ? '${f.manualRate}: ${h['approved_by']}' : f.autoRate}'
                  ' · ${h['status']}${h['withdrawn_reason'] == null ? '' : ' (${h['withdrawn_reason']})'}',
                  style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
                ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _currencyRow(FxPolicy p) {
    final f = FxStrings.of(context);
    final rate = _rates.rates.where((r) => r.currency == p.currency).firstOrNull;
    final status = !p.acceptCash
        ? f.reasonText('NOT_ACCEPTED')
        : rate == null
        ? ''
        : rate.available
        ? '${f.today}: ${f.rateLine(p.currency, rate.rate ?? '')} · ${rate.basis == 'MANUAL' ? f.manualRate : f.autoRate}'
        : f.reasonText(rate.unavailableReason);
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.sm),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(f.currencyName(p.currency), style: const TextStyle(fontWeight: FontWeight.w700)),
                Text(
                  '${p.mode == 'MANUAL_DAILY' ? f.modeManual : f.modeAuto} · ${f.margin} ${(p.marginBps / 100).toStringAsFixed(2)}'
                  ' · ${f.maxAge} ${p.maxRateAgeDays}',
                  style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
                ),
                Text(status, key: Key('fxStatus-${p.currency}'), style: const TextStyle(fontSize: 12)),
              ],
            ),
          ),
          IconButton(
            key: Key('fxEditPolicy-${p.currency}'),
            onPressed: _busy ? null : () => _editPolicy(p),
            icon: const Icon(Icons.edit_outlined),
          ),
          if (p.acceptCash)
            TextButton(
              key: Key('fxManual-${p.currency}'),
              onPressed: _busy ? null : () => _manual(p.currency),
              child: Text(f.enterRate),
            ),
          if (rate != null && rate.available)
            TextButton(
              key: Key('fxWithdraw-${p.currency}'),
              onPressed: _busy
                  ? null
                  : () => _run(() => widget.api.withdraw(rate.appliedRateId!, 'Withdrawn by the Store Admin')),
              child: Text(f.withdraw),
            ),
        ],
      ),
    );
  }
}

class _PolicyDialog extends StatefulWidget {
  const _PolicyDialog({required this.policy});

  final FxPolicy policy;

  @override
  State<_PolicyDialog> createState() => _PolicyDialogState();
}

class _PolicyDialogState extends State<_PolicyDialog> {
  late bool _accept = widget.policy.acceptCash;
  late String _mode = widget.policy.mode;
  late final _margin = TextEditingController(text: (widget.policy.marginBps / 100).toStringAsFixed(2));
  late int _age = widget.policy.maxRateAgeDays;
  String? _error;

  @override
  void dispose() {
    _margin.dispose();
    super.dispose();
  }

  void _save() {
    final m = RegExp(r'^(\d{1,2})(?:[.,](\d{1,2}))?$').firstMatch(_margin.text.trim());
    final bps = m == null ? null : int.parse(m.group(1)!) * 100 + int.parse((m.group(2) ?? '').padRight(2, '0'));
    if (bps == null || bps > 2000) {
      setState(() => _error = '0 – 20 %');
      return;
    }
    Navigator.of(context).pop(widget.policy.toJson(acceptCash: _accept, mode: _mode, marginBps: bps, maxRateAgeDays: _age));
  }

  @override
  Widget build(BuildContext context) {
    final f = FxStrings.of(context);
    return AlertDialog(
      key: const Key('fxPolicyDialog'),
      title: Text(f.currencyName(widget.policy.currency)),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SwitchListTile(
              key: const Key('fxAccept'),
              contentPadding: EdgeInsets.zero,
              title: Text(f.acceptCash),
              value: _accept,
              onChanged: (v) => setState(() => _accept = v),
            ),
            DropdownButtonFormField<String>(
              key: const Key('fxMode'),
              isExpanded: true,
              initialValue: _mode,
              decoration: InputDecoration(labelText: f.mode),
              items: [
                DropdownMenuItem(value: 'MANUAL_DAILY', child: Text(f.modeManual)),
                DropdownMenuItem(value: 'PUBLISHED_MINUS_MARGIN', child: Text(f.modeAuto)),
              ],
              onChanged: (v) => setState(() => _mode = v ?? _mode),
            ),
            TextField(
              key: const Key('fxMargin'),
              controller: _margin,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(labelText: f.margin),
            ),
            DropdownButtonFormField<int>(
              key: const Key('fxMaxAge'),
              isExpanded: true,
              initialValue: _age,
              decoration: InputDecoration(labelText: f.maxAge),
              items: [for (var d = 0; d <= 7; d++) DropdownMenuItem(value: d, child: Text('$d'))],
              onChanged: (v) => setState(() => _age = v ?? _age),
            ),
            if (_error != null) Text(_error!, style: const TextStyle(color: AppColors.danger)),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(AppStrings.of(context).cancel)),
        FilledButton(key: const Key('fxPolicySave'), onPressed: _save, child: Text(f.save)),
      ],
    );
  }
}

class _ManualRateDialog extends StatefulWidget {
  const _ManualRateDialog({required this.currency});

  final String currency;

  @override
  State<_ManualRateDialog> createState() => _ManualRateDialogState();
}

class _ManualRateDialogState extends State<_ManualRateDialog> {
  final _rate = TextEditingController();
  final _reason = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _rate.dispose();
    _reason.dispose();
    super.dispose();
  }

  void _save() {
    final r = _rate.text.trim().replaceAll(',', '.');
    if (!RegExp(r'^\d{1,2}(\.\d{1,6})?$').hasMatch(r) || RegExp(r'^0+(\.0*)?$').hasMatch(r)) {
      setState(() => _error = FxStrings.of(context).rateField);
      return;
    }
    if (_reason.text.trim().length < 3) {
      setState(() => _error = FxStrings.of(context).reason);
      return;
    }
    Navigator.of(context).pop((r, _reason.text.trim()));
  }

  @override
  Widget build(BuildContext context) {
    final f = FxStrings.of(context);
    return AlertDialog(
      key: const Key('fxManualDialog'),
      title: Text('${f.enterRate} · ${widget.currency}'),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: const Key('fxManualRate'),
              controller: _rate,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(labelText: f.rateField),
            ),
            TextField(
              key: const Key('fxManualReason'),
              controller: _reason,
              maxLength: 300,
              decoration: InputDecoration(labelText: f.reason),
            ),
            if (_error != null) Text(_error!, style: const TextStyle(color: AppColors.danger)),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(AppStrings.of(context).cancel)),
        FilledButton(key: const Key('fxManualSave'), onPressed: _save, child: Text(f.save)),
      ],
    );
  }
}
