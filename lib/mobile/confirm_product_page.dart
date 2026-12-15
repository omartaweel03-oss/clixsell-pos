import 'package:flutter/material.dart';

import '../l10n/pos_link_strings.dart';
import '../models/product.dart';
import '../theme/app_theme.dart';
import 'phone_link.dart';

/// The product found for the scanned barcode: the cashier checks it, chooses the quantity and sends it
/// to the invoice open on the desktop POS. Shows the store's selling price and stock only (never a
/// cost price). The desktop adds it with its own rules and answers; the answer is shown here.
class ConfirmProductPage extends StatefulWidget {
  const ConfirmProductPage({
    super.key,
    required this.product,
    required this.link,
    required this.onPair,
  });

  final Product product;
  final PhoneLink link;
  final Future<void> Function() onPair;

  @override
  State<ConfirmProductPage> createState() => _ConfirmProductPageState();
}

class _ConfirmProductPageState extends State<ConfirmProductPage> {
  int _quantity = 1;
  bool _sending = false;
  SendResult? _result;

  /// The desktop invoice this product is confirmed for: the one open when this screen opened (or, if
  /// the phone was not paired then, at the first send). A send never goes to another invoice; after
  /// "invoice changed" the cashier must explicitly choose "Send to the new invoice".
  String? _boundCart;

  @override
  void initState() {
    super.initState();
    _boundCart = widget.link.isConnected ? widget.link.state?.cartId : null;
  }

  int get _max => widget.product.quantity.clamp(1, 99);

  Future<void> _send({String? sameId}) async {
    setState(() {
      _sending = true;
      _result = null;
    });
    final r = await widget.link.send(
      widget.product,
      _quantity,
      clientItemId: sameId,
      cartId: _boundCart,
    );
    if (!mounted) return;
    setState(() {
      _sending = false;
      _result = r;
      if (_isStale(r)) {
        // the invoice changed: unbind, so only an explicit "Send to the new invoice" press sends again
        _boundCart = null;
      } else {
        _boundCart ??= r.cartId;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = PosLinkStrings.of(context);
    final p = widget.product;
    final r = _result;
    final done = r?.kind == SendKind.added;
    return Scaffold(
      appBar: AppBar(title: Text(t.confirmTitle)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(AppSpacing.lg),
          children: [
            Text(
              p.name,
              key: const Key('confirmName'),
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: AppSpacing.xs),
            Directionality(
              textDirection: TextDirection.ltr,
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: Text(
                  p.barcode,
                  style: const TextStyle(color: AppColors.textSecondary),
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            _Info(
              label: t.price,
              value: '₪ ${p.price.toStringAsFixed(2)}',
              valueKey: 'confirmPrice',
            ),
            _Info(
              label: t.inStock,
              value: '${p.quantity}',
              valueKey: 'confirmStock',
            ),
            const SizedBox(height: AppSpacing.md),
            Text(
              t.quantity,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            Row(
              children: [
                IconButton.outlined(
                  key: const Key('qtyMinus'),
                  onPressed: _sending || done || _quantity <= 1
                      ? null
                      : () => setState(() => _quantity--),
                  icon: const Icon(Icons.remove),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.lg,
                  ),
                  child: Text(
                    '$_quantity',
                    key: const Key('qtyValue'),
                    style: const TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                IconButton.outlined(
                  key: const Key('qtyPlus'),
                  onPressed: _sending || done || _quantity >= _max
                      ? null
                      : () => setState(() => _quantity++),
                  icon: const Icon(Icons.add),
                ),
                const SizedBox(width: AppSpacing.sm),
                Flexible(
                  child: Text(
                    t.pieces,
                    style: const TextStyle(color: AppColors.textSecondary),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.lg),
            ListenableBuilder(
              listenable: widget.link,
              builder: (context, _) {
                if (!widget.link.isConnected && r == null) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        t.mustPairFirst,
                        key: const Key('confirmMustPair'),
                        style: const TextStyle(color: AppColors.warning),
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      OutlinedButton.icon(
                        key: const Key('confirmPair'),
                        onPressed: widget.onPair,
                        icon: const Icon(Icons.phonelink_rounded),
                        label: Text(t.connectToDesktop),
                      ),
                    ],
                  );
                }
                return const SizedBox.shrink();
              },
            ),
            if (r != null) ...[
              _ResultBox(result: r, quantity: _quantity, name: p.name),
              const SizedBox(height: AppSpacing.md),
            ],
            if (!done)
              FilledButton.icon(
                key: const Key('confirmSend'),
                onPressed: _sending || p.quantity <= 0
                    ? null
                    : () => _send(sameId: _retryId(r)),
                icon: _sending
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.send_rounded),
                label: Text(
                  _sending
                      ? t.waitingForDesktop
                      : _isStale(r)
                      ? t.sendToNewInvoice
                      : t.sendToDesktop,
                ),
              ),
            if (done || r != null) ...[
              const SizedBox(height: AppSpacing.sm),
              OutlinedButton(
                key: const Key('confirmScanNext'),
                onPressed: () => Navigator.of(context).pop(),
                child: Text(t.scanNext),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// A retry after "not confirmed" resends the SAME item to the SAME invoice (never added twice).
  /// After a definite refusal the next send is a new item; after "invoice changed" it goes to the new
  /// invoice only because the cashier pressed "Send to the new invoice".
  static bool _isStale(SendResult? r) =>
      r != null &&
      r.code == 'STALE_CART' &&
      (r.kind == SendKind.refused || r.kind == SendKind.rejected);

  String? _retryId(SendResult? r) =>
      r != null && (r.kind == SendKind.unconfirmed) ? r.clientItemId : null;
}

class _Info extends StatelessWidget {
  const _Info({
    required this.label,
    required this.value,
    required this.valueKey,
  });

  final String label;
  final String value;
  final String valueKey;

  @override
  Widget build(BuildContext context) => Padding(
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
          key: Key(valueKey),
          style: const TextStyle(fontWeight: FontWeight.w700),
        ),
      ],
    ),
  );
}

class _ResultBox extends StatelessWidget {
  const _ResultBox({
    required this.result,
    required this.quantity,
    required this.name,
  });

  final SendResult result;
  final int quantity;
  final String name;

  @override
  Widget build(BuildContext context) {
    final t = PosLinkStrings.of(context);
    final (IconData icon, Color color, String text) = switch (result.kind) {
      SendKind.added => (
        Icons.check_circle_rounded,
        AppColors.success,
        t.addedToInvoice(name, quantity),
      ),
      SendKind.refused => (
        Icons.block_rounded,
        AppColors.danger,
        t.notAdded(t.outcome(result.code)),
      ),
      SendKind.rejected => (
        Icons.block_rounded,
        AppColors.danger,
        t.sendError(result.code),
      ),
      SendKind.unconfirmed => (
        Icons.help_outline_rounded,
        AppColors.warning,
        t.unconfirmed,
      ),
      SendKind.connectionLost => (
        Icons.link_off_rounded,
        AppColors.warning,
        t.lostConnectionCheckDesktop,
      ),
      SendKind.notPaired => (
        Icons.link_off_rounded,
        AppColors.warning,
        t.mustPairFirst,
      ),
    };
    return Container(
      key: Key('sendResult-${result.kind.name}'),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Icon(icon, color: color),
          const SizedBox(width: AppSpacing.sm),
          Expanded(child: Text(text)),
        ],
      ),
    );
  }
}
