import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/checkout_strings.dart';
import '../../l10n/fx_strings.dart';
import '../../models/fx.dart';
import '../../theme/app_theme.dart';
import '../../utils/formatters.dart';

/// Cash payment (store upgrade, feature 3): "How much did the customer give
/// you?" Shows the total due, the amount received, and the change due or the
/// amount still to pay. Returns the amount received in cents (agorot), or
/// null when cancelled. Complete is enabled only when the amount covers the
/// total; the server checks it again against its own total.
///
/// V10: with [rates] the cashier may choose USD / EUR / JOD for the whole invoice. The dialog shows today's rate,
/// its source and date, the exact ILS value (rounded down, as the backend) and the ILS change; it warns when the
/// change cannot be paid with the store's smallest ILS coin (nothing is rounded). The backend decides again.
class CashPaymentDialog extends StatefulWidget {
  const CashPaymentDialog({super.key, required this.totalCents, this.rates = FxRates.none});

  final int totalCents;
  final FxRates rates;

  static Future<int?> show(BuildContext context, int totalCents) async =>
      (await showWithCurrencies(context, totalCents, FxRates.none))?.ilsCents;

  static Future<CashPayment?> showWithCurrencies(BuildContext context, int totalCents, FxRates rates) =>
      showDialog<CashPayment>(
        context: context,
        barrierDismissible: false,
        builder: (_) => CashPaymentDialog(totalCents: totalCents, rates: rates),
      );

  /// "50", "50.5", "50,50", Arabic-Indic digits too. Null when not a positive
  /// amount with at most 2 decimals. Exact: no floating-point parsing.
  static int? parseCents(String input) {
    var v = input.trim();
    const arabic = '٠١٢٣٤٥٦٧٨٩';
    for (var i = 0; i < 10; i++) {
      v = v.replaceAll(arabic[i], '$i');
    }
    v = v.replaceAll('٫', '.').replaceAll(',', '.');
    final m = RegExp(r'^(\d{1,7})(?:\.(\d{1,2}))?$').firstMatch(v);
    if (m == null) return null;
    final whole = int.parse(m.group(1)!);
    final frac = (m.group(2) ?? '').padRight(2, '0');
    final cents = whole * 100 + int.parse(frac);
    return cents > 0 ? cents : null;
  }

  /// Quick amounts: the exact total, then the next round banknote amounts.
  static List<int> quickAmounts(int totalCents) {
    final out = <int>{totalCents};
    for (final note in const [10, 20, 50, 100, 200]) {
      final n = note * 100;
      final up = ((totalCents + n - 1) ~/ n) * n;
      if (up > totalCents) out.add(up);
    }
    final list = out.toList()..sort();
    return list.take(5).toList();
  }

  @override
  State<CashPaymentDialog> createState() => _CashPaymentDialogState();
}

/// What the customer handed over: ILS cents, or a foreign amount (exact text) at the rate shown.
class CashPayment {
  const CashPayment.ils(int cents) : ilsCents = cents, currency = 'ILS', foreignAmount = null, appliedRateId = null;

  const CashPayment.foreign(this.currency, String amount, int rateId)
      : foreignAmount = amount,
        appliedRateId = rateId,
        ilsCents = null;

  final String currency;
  final int? ilsCents;
  final String? foreignAmount;
  final int? appliedRateId;

  bool get isForeign => currency != 'ILS';
}

class _CashPaymentDialogState extends State<CashPaymentDialog> {
  final _amount = TextEditingController();
  String _currency = 'ILS';

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  FxRate? get _rate => _currency == 'ILS'
      ? null
      : widget.rates.usable.where((r) => r.currency == _currency).firstOrNull;

  int? get _cents => _currency == 'ILS' ? CashPaymentDialog.parseCents(_amount.text) : _foreignIls;

  int? get _foreignMinor => FxMath.parseMinor(_amount.text, _currency);

  /// The ILS value of the foreign amount at today's rate (agorot, rounded down).
  int? get _foreignIls {
    final m = _foreignMinor, r = _rate;
    if (m == null || r == null || r.ppm == null) return null;
    return FxMath.convertToIls(m, r.ppm!, _currency);
  }

  bool get _payable {
    if (_currency == 'ILS') return true;
    final c = _cents;
    return c == null || (c - widget.totalCents) % widget.rates.ilsChangeUnitMinor == 0;
  }

  bool get _ok => (_cents ?? -1) >= widget.totalCents && _payable;

  bool _closed = false;

  /// Closes once: a fast double tap must not pop the page under the dialog.
  void _submit() {
    if (!_ok || _closed) return;
    _closed = true;
    Navigator.of(context).pop(
      _currency == 'ILS'
          ? CashPayment.ils(_cents!)
          : CashPayment.foreign(_currency, FxMath.format(_foreignMinor!, _currency), _rate!.appliedRateId!),
    );
  }

  void _choose(String c) => setState(() {
    _currency = c;
    _amount.clear();
  });

  void _set(int cents) {
    final text = cents % 100 == 0
        ? '${cents ~/ 100}'
        : (cents / 100).toStringAsFixed(2);
    setState(
      () => _amount.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = CheckoutStrings.of(context);
    final f = FxStrings.of(context);
    final cents = _cents;
    final rate = _rate;
    final typed = _amount.text.trim().isNotEmpty;

    Widget line(String label, String value, {Color? color, Key? key}) =>
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: const TextStyle(color: AppColors.textSecondary),
                ),
              ),
              Text(
                value,
                key: key,
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  color: color ?? AppColors.textPrimary,
                ),
              ),
            ],
          ),
        );

    Widget result;
    if (!typed) {
      result = const SizedBox(height: 36);
    } else if (cents == null) {
      result = Text(
        t.invalidAmount,
        key: const Key('cashInvalid'),
        style: const TextStyle(color: AppColors.danger),
      );
    } else if (cents >= widget.totalCents) {
      result = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (rate != null)
            line(f.convertedIls, Formatters.currency(cents / 100), key: const Key('fxConverted')),
          line(
            rate == null ? t.changeDue : f.changeIls,
            Formatters.currency((cents - widget.totalCents) / 100),
            color: _payable ? AppColors.success : AppColors.danger,
            key: const Key('cashChange'),
          ),
          if (!_payable)
            Text(
              f.changeNotPayable(Formatters.currency(widget.rates.ilsChangeUnitMinor / 100)),
              key: const Key('fxChangeNotPayable'),
              style: const TextStyle(color: AppColors.danger, fontSize: 12),
            ),
        ],
      );
    } else {
      result = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (rate != null)
            line(f.convertedIls, Formatters.currency(cents / 100), key: const Key('fxConverted')),
          line(
            rate == null ? t.remaining : f.stillToPayIls,
            Formatters.currency((widget.totalCents - cents) / 100),
            color: AppColors.danger,
            key: const Key('cashRemaining'),
          ),
          Text(
            t.notEnough,
            style: const TextStyle(color: AppColors.danger, fontSize: 12),
          ),
        ],
      );
    }

    return AlertDialog(
      key: const Key('cashDialog'),
      title: Text(t.cashTitle),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            line(
              t.totalDue,
              Formatters.currency(widget.totalCents / 100),
              color: AppColors.primary,
              key: const Key('cashTotalDue'),
            ),
            if (widget.rates.usable.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.sm),
              Text(f.paidWith, style: const TextStyle(color: AppColors.textSecondary)),
              const SizedBox(height: 4),
              Wrap(
                spacing: AppSpacing.sm,
                children: [
                  for (final c in ['ILS', ...widget.rates.usable.map((r) => r.currency)])
                    ChoiceChip(
                      key: Key('fxCurrency-$c'),
                      label: Text(c),
                      selected: _currency == c,
                      onSelected: (_) => _choose(c),
                    ),
                ],
              ),
            ],
            if (rate != null) ...[
              const SizedBox(height: AppSpacing.sm),
              Text(
                f.rateLine(rate.currency, rate.rate ?? ''),
                key: const Key('fxRateLine'),
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              Text(
                [
                  rate.basis == 'MANUAL' ? f.manualRate : f.autoRate,
                  f.rateDate(rate.businessDate ?? ''),
                  if (rate.publishedDate != null) f.publishedOn(rate.publishedDate!, rate.ageDays ?? 0),
                ].join(' · '),
                key: const Key('fxRateSource'),
                style: const TextStyle(color: AppColors.textSecondary, fontSize: 12),
              ),
              Text(f.changeInIls, style: const TextStyle(color: AppColors.textSecondary, fontSize: 12)),
            ],
            const SizedBox(height: AppSpacing.md),
            TextField(
              key: const Key('cashReceivedField'),
              controller: _amount,
              autofocus: true,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'[0-9٠-٩.,٫]')),
                LengthLimitingTextInputFormatter(10),
              ],
              decoration: InputDecoration(
                labelText: rate == null ? t.amountReceived : f.amountIn(rate.currency),
                hintText: t.amountHint,
                prefixIcon: const Icon(Icons.payments_outlined),
              ),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: AppSpacing.sm),
            if (rate == null)
            Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.sm,
              children: [
                for (final q in CashPaymentDialog.quickAmounts(
                  widget.totalCents,
                ))
                  OutlinedButton(
                    key: Key('cashQuick-$q'),
                    onPressed: () => _set(q),
                    child: Text(
                      q == widget.totalCents
                          ? t.exactAmount
                          : Formatters.currency(q / 100),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.md),
            result,
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const Key('cashCancel'),
          onPressed: () {
            if (_closed) return;
            _closed = true;
            Navigator.of(context).pop();
          },
          child: Text(t.cancel),
        ),
        FilledButton.icon(
          key: const Key('cashConfirm'),
          onPressed: _ok ? _submit : null,
          icon: const Icon(Icons.check_circle_outline_rounded),
          label: Text(t.completePayment),
        ),
      ],
    );
  }
}
