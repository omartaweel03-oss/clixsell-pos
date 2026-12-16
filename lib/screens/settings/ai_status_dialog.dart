import 'package:flutter/material.dart';

import '../../l10n/app_strings.dart';
import '../../mobile/identify/photo_identification.dart';

/// Settings → AI Mobile (Store Admin): the real state of photo identification on THIS store server
/// (`GET /api/ai/status`). Read only: the AI key is set up on the store server computer by the owner
/// (docs/AI_IDENTIFICATION.md); the desktop app never sees or stores it.
class AiStatusDialog extends StatefulWidget {
  const AiStatusDialog({super.key, required this.api});

  final AiApi api;

  @override
  State<AiStatusDialog> createState() => _AiStatusDialogState();
}

class _AiStatusDialogState extends State<AiStatusDialog> {
  late Future<AiStatus> _status = widget.api.status();

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context);
    return AlertDialog(
      key: const Key('aiStatusDialog'),
      title: Text(s.aiStatusTitle),
      content: SizedBox(
        width: 460,
        child: FutureBuilder<AiStatus>(
          future: _status,
          builder: (context, snap) {
            if (snap.connectionState != ConnectionState.done) {
              return const SizedBox(height: 64, child: Center(child: CircularProgressIndicator()));
            }
            final st = snap.data;
            final ready = st != null && st.available;
            final stateText = st == null ? s.aiStateUnreadable : s.aiStateText(st.state);
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      ready ? Icons.check_circle_outline : Icons.info_outline,
                      color: ready ? Colors.green.shade700 : Colors.orange.shade800,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        stateText,
                        key: const Key('aiStatusState'),
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
                if (ready && st.model != null) ...[
                  const SizedBox(height: 6),
                  Text(s.aiStatusModel(st.model!), key: const Key('aiStatusModel')),
                ],
                const SizedBox(height: 12),
                Text(s.aiStatusExplain),
              ],
            );
          },
        ),
      ),
      actions: [
        TextButton(
          key: const Key('aiStatusRefresh'),
          onPressed: () {
            final next = widget.api.status();
            setState(() {
              _status = next;
            });
          },
          child: Text(s.aiStatusRefresh),
        ),
        FilledButton(
          key: const Key('aiStatusClose'),
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.close),
        ),
      ],
    );
  }
}
