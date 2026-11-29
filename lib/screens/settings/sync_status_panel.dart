import 'package:flutter/material.dart';

import '../../l10n/sync_strings.dart';
import '../../models/sync_status.dart';
import '../../services/settings_api_client.dart';
import '../../theme/app_theme.dart';

/// Settings → central synchronization status (Offline & Sync Phase 2/3).
/// Read-only; System Admin and Store Admin only (the server refuses Cashiers and limits a Store Admin to their own
/// store's records). Honest by design: "Synchronized" appears only when the server says so — never while records
/// wait, are held for review, or no central server is set up.
class SyncStatusPanel extends StatefulWidget {
  const SyncStatusPanel({super.key, required this.api});

  final SettingsApiClient api;

  @override
  State<SyncStatusPanel> createState() => _SyncStatusPanelState();
}

class _SyncStatusPanelState extends State<SyncStatusPanel> {
  SyncStatus? _status;
  bool _failed = false;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final st = await widget.api.syncStatus();
      if (!mounted) return;
      setState(() {
        _status = st;
        _failed = false;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = SyncStrings.of(context);
    final st = _status;
    final (
      String key,
      IconData icon,
      Color color,
      Color soft,
      String label,
      String detail,
    ) = switch (_failed || st == null ? null : st.state) {
      null => (
        'unavailable',
        Icons.help_outline_rounded,
        AppColors.textSecondary,
        AppColors.background,
        s.cannotRead,
        s.cannotReadDetail,
      ),
      SyncState.notConfigured => (
        'notConfigured',
        Icons.cloud_off_outlined,
        AppColors.textSecondary,
        AppColors.background,
        s.notConfigured,
        s.notConfiguredDetail(st!.waiting),
      ),
      SyncState.synced => (
        'synced',
        Icons.cloud_done_outlined,
        AppColors.success,
        AppColors.successSoft,
        s.synced,
        s.syncedDetail,
      ),
      SyncState.pending => (
        'pending',
        Icons.cloud_upload_outlined,
        AppColors.info,
        AppColors.infoSoft,
        s.pending,
        s.pendingDetail(st!.waiting),
      ),
      SyncState.error => (
        'error',
        Icons.cloud_sync_outlined,
        AppColors.warning,
        AppColors.warningSoft,
        s.error,
        s.errorDetail(st!.waiting, st.lastErrorCode ?? ''),
      ),
      SyncState.blocked => (
        'blocked',
        Icons.pause_circle_outline_rounded,
        AppColors.danger,
        AppColors.dangerSoft,
        s.blocked,
        s.blockedDetail(st!.blockedOwnStore),
      ),
      SyncState.quarantined => (
        'quarantined',
        Icons.report_gmailerrorred_outlined,
        AppColors.danger,
        AppColors.dangerSoft,
        s.quarantined,
        s.quarantinedDetail(st!.quarantined),
      ),
    };
    return Container(
      key: const Key('syncStatusPanel'),
      padding: const EdgeInsets.all(AppSpacing.lg),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppSpacing.radiusMd),
        border: Border.all(color: AppColors.border),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(AppSpacing.sm),
            decoration: BoxDecoration(
              color: soft,
              borderRadius: BorderRadius.circular(AppSpacing.radiusSm),
            ),
            child: Icon(icon, color: color),
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: AppSpacing.sm,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      s.title,
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    if (!_loading)
                      Container(
                        key: Key('syncState-$key'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.sm,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: soft,
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Text(
                          label,
                          style: TextStyle(
                            color: color,
                            fontWeight: FontWeight.w600,
                            fontSize: 12,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: AppSpacing.xs),
                if (!_loading)
                  Text(
                    detail,
                    key: const Key('syncStatusDetail'),
                    style: const TextStyle(color: AppColors.textSecondary),
                  ),
                if (!_loading && st != null && !_failed) ...[
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    s.counts(st.pending, st.sent, st.acked),
                    key: const Key('syncStatusCounts'),
                    style: const TextStyle(
                      color: AppColors.textMuted,
                      fontSize: 12,
                    ),
                  ),
                  if (st.lastSuccessAt != null)
                    Text(
                      s.lastSuccess(st.lastSuccessAt!),
                      style: const TextStyle(
                        color: AppColors.textMuted,
                        fontSize: 12,
                      ),
                    ),
                ],
              ],
            ),
          ),
          IconButton(
            key: const Key('syncStatusRefresh'),
            tooltip: s.refresh,
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
    );
  }
}
