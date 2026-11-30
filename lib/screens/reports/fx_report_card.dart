import 'package:flutter/material.dart';

import '../../l10n/fx_strings.dart';
import '../../models/report.dart';
import '../../services/report_api_client.dart';
import '../../theme/app_theme.dart';
import '../../utils/formatters.dart';

/// V10: foreign cash of the period, per currency (shown only when there is any). Loaded on its own: the other
/// report cards never wait for it or fail because of it.
class FxReportCard extends StatefulWidget {
  const FxReportCard({super.key, required this.api, required this.period});

  final ReportApiClient api;
  final ReportPeriod period;

  @override
  State<FxReportCard> createState() => _FxReportCardState();
}

class _FxReportCardState extends State<FxReportCard> {
  List<Map<String, dynamic>> _lines = const [];

  @override
  void initState() {
    super.initState();
    widget.api.fxReport(widget.period).then((r) {
      if (mounted) {
        setState(() => _lines = [for (final c in (r['currencies'] as List? ?? const [])) c as Map<String, dynamic>]);
      }
    }, onError: (_) {});
  }

  @override
  Widget build(BuildContext context) {
    if (_lines.isEmpty) return const SizedBox.shrink();
    final f = FxStrings.of(context);
    String ils(Object? v) => Formatters.currency(double.parse('$v'));
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.lg),
      child: Container(
        key: const Key('fxReportCard'),
        padding: const EdgeInsets.all(AppSpacing.lg),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(AppSpacing.radiusMd),
          border: Border.all(color: AppColors.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(f.report, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
            const SizedBox(height: AppSpacing.sm),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: DataTable(
                columns: [
                  DataColumn(label: Text(f.paidWith)),
                  DataColumn(label: Text(f.sales), numeric: true),
                  DataColumn(label: Text(f.received), numeric: true),
                  DataColumn(label: Text(f.convertedIls), numeric: true),
                  DataColumn(label: Text(f.revenueIls), numeric: true),
                  DataColumn(label: Text(f.changeIls), numeric: true),
                  DataColumn(label: Text(f.refundedIls), numeric: true),
                  DataColumn(label: Text(f.countedDifference), numeric: true),
                ],
                rows: [
                  for (final l in _lines)
                    DataRow(
                      key: ValueKey('fxReport-${l['currency']}'),
                      cells: [
                        DataCell(Text('${l['currency']}')),
                        DataCell(Text('${l['sales']}')),
                        DataCell(Text('${l['tendered']} ${l['currency']}')),
                        DataCell(Text(ils(l['convertedIls']))),
                        DataCell(Text(ils(l['revenueIls']))),
                        DataCell(Text(ils(l['changeIls']))),
                        DataCell(Text(ils(l['refundedIls']))),
                        DataCell(Text('${l['countedDifference']} ${l['currency']}')),
                      ],
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
