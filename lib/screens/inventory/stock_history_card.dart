import 'package:flutter/material.dart';

import '../../l10n/app_strings.dart';
import '../../services/api_http.dart';
import '../../state/product_store.dart';
import '../../theme/app_theme.dart';

/// M5.1: the product's stock movements — manual changes (with the reason), sales and returns — newest first, in
/// pieces (a carton counts all its pieces). Read only; built by the backend from existing records.
class StockHistoryCard extends StatefulWidget {
  const StockHistoryCard({super.key, required this.productId});

  final String productId;

  @override
  State<StockHistoryCard> createState() => _StockHistoryCardState();
}

class _StockHistoryCardState extends State<StockHistoryCard> {
  Map<String, dynamic>? _data;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final d = await ProductStoreScope.read(context).stockHistory(widget.productId);
      if (mounted) setState(() => _data = d);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context);
    final entries = (_data?['entries'] as List?)?.cast<Map<String, dynamic>>() ?? const [];
    return Container(
      key: const Key('stockHistoryCard'),
      margin: const EdgeInsets.only(top: AppSpacing.lg),
      padding: const EdgeInsets.all(AppSpacing.lg),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(s.stockHistoryTitle, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
          const SizedBox(height: AppSpacing.xs),
          Text(s.stockHistoryHint, style: const TextStyle(color: AppColors.textMuted, fontSize: 12)),
          const SizedBox(height: AppSpacing.sm),
          if (_error != null)
            Text(_error!, style: const TextStyle(color: AppColors.danger))
          else if (_data == null)
            const Padding(padding: EdgeInsets.all(AppSpacing.md), child: Center(child: CircularProgressIndicator()))
          else if (entries.isEmpty)
            Text(s.stockHistoryEmpty, key: const Key('stockHistoryEmpty'))
          else
            for (final e in entries) _row(s, e),
        ],
      ),
    );
  }

  Widget _row(AppStrings s, Map<String, dynamic> e) {
    final change = (e['change'] as num).toInt();
    final kind = e['kind'] as String;
    final label = switch (kind) {
      'SOLD' => s.stockKindSold,
      'RETURNED' => s.stockKindReturned,
      _ => s.stockKindAdjusted,
    };
    final details = [
      '${e['at']}'.replaceFirst('T', ' '),
      if (e['user'] != null) '${e['user']}',
      if (e['reference'] != null) '${e['reference']}',
      if (e['reason'] != null) '${s.stockReasonShort}: ${e['reason']}',
    ].join(' · ');
    return Padding(
      key: Key('stockHistory-$kind-${e['at']}'),
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: const TextStyle(fontWeight: FontWeight.w600)),
                Text(details, style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
              ],
            ),
          ),
          Text(
            change > 0 ? '+$change' : '$change',
            style: TextStyle(
              fontWeight: FontWeight.w700,
              color: change > 0 ? AppColors.success : AppColors.danger,
            ),
          ),
        ],
      ),
    );
  }
}
