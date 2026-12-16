import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/update_strings.dart';
import '../../models/update_status.dart';
import '../../services/update_api_client.dart';
import '../../theme/app_theme.dart';

/// Settings → Software updates (System Admin, Store Admin).
///
/// Shows only what the store server REALLY knows: the release it runs, what setup/the updater recorded, and the
/// last report of the ClixSellUpdater service (state, signed target version, bytes actually downloaded). Nothing is
/// simulated: no report = "no report"; the progress bar is drawn only from real byte counts.
/// "Check for updates" and "Postpone" are requests the updater honours within ~30 s; neither can skip a safety
/// check, and update sources, trust and keys can never be changed from here.
class UpdateStatusPanel extends StatefulWidget {
  const UpdateStatusPanel({
    super.key,
    required this.api,
    this.pollEvery = const Duration(seconds: 5),
  });

  final UpdateApiClient api;

  /// Refresh interval while the page is open (tests: Duration.zero = no timer).
  final Duration pollEvery;

  @override
  State<UpdateStatusPanel> createState() => _UpdateStatusPanelState();
}

class _UpdateStatusPanelState extends State<UpdateStatusPanel> {
  UpdateStatus? _status;
  bool _failed = false;
  bool _loading = true;
  bool _busy = false;
  String? _message;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _load();
    if (widget.pollEvery > Duration.zero) {
      _timer = Timer.periodic(widget.pollEvery, (_) {
        if (!_busy) _load(quiet: true);
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load({bool quiet = false}) async {
    if (!quiet) setState(() => _loading = true);
    try {
      final st = await widget.api.status();
      if (!mounted) return;
      setState(() {
        _status = st;
        _failed = false;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      // keep the last known status: while an update installs, the server is briefly stopped
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  Future<void> _act(Future<void> Function() action, {String? done}) async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await action();
      if (!mounted) return;
      setState(() => _message = done);
    } catch (_) {
      if (!mounted) return;
      setState(() => _message = UpdateStrings.of(context).actionFailed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    await _load(quiet: true);
  }

  static String _bytes(int n) {
    if (n >= 1024 * 1024) return '${(n / (1024 * 1024)).toStringAsFixed(1)} MB';
    if (n >= 1024) return '${(n / 1024).toStringAsFixed(0)} KB';
    return '$n B';
  }

  static String _when(DateTime t) {
    final l = t.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${l.year}-${two(l.month)}-${two(l.day)} ${two(l.hour)}:${two(l.minute)}';
  }

  static String _key(UpdaterState s) => s.name;

  @override
  Widget build(BuildContext context) {
    final s = UpdateStrings.of(context);
    final st = _status;
    final rep = st?.updater;
    final lastWasInstalling = rep?.state == UpdaterState.installing;

    final (String key, IconData icon, Color color, Color soft, String label, String detail) = switch ((
      _failed,
      st,
      rep,
    )) {
      (true, _, _) when lastWasInstalling => (
        'restarting',
        Icons.restart_alt_rounded,
        AppColors.info,
        AppColors.infoSoft,
        s.restarting,
        s.restartingDetail,
      ),
      (true, _, _) || (_, null, _) => (
        'unavailable',
        Icons.help_outline_rounded,
        AppColors.textSecondary,
        AppColors.background,
        s.cannotRead,
        s.cannotReadDetail,
      ),
      (_, _, null) => (
        'noReport',
        Icons.info_outline_rounded,
        AppColors.textSecondary,
        AppColors.background,
        s.noReport,
        s.noReportDetail,
      ),
      (_, _, final UpdaterReport r) => (
        _key(r.state),
        _iconFor(r.state),
        _colorFor(r.state),
        _softFor(r.state),
        s.stateLabel(_key(r.state)),
        s.stateExplain(_key(r.state)),
      ),
    };

    final run = st?.running;
    final inst = st?.installation;
    final muted = const TextStyle(color: AppColors.textMuted, fontSize: 12);
    final canAct = !_busy && !_loading && st != null && !_failed;
    final postponed = st?.postponedUntil;
    final fraction = rep?.state == UpdaterState.downloading ? rep?.fraction : null;

    return Container(
      key: const Key('updateStatusPanel'),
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
            decoration: BoxDecoration(color: soft, borderRadius: BorderRadius.circular(AppSpacing.radiusSm)),
            child: Icon(icon, color: color),
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: AppSpacing.sm,
                  runSpacing: AppSpacing.xs,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      s.title,
                      style: const TextStyle(fontWeight: FontWeight.w700, color: AppColors.textPrimary),
                    ),
                    if (!_loading)
                      Container(
                        key: Key('updateState-$key'),
                        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm, vertical: 2),
                        decoration: BoxDecoration(color: soft, borderRadius: BorderRadius.circular(99)),
                        child: Text(
                          label,
                          style: TextStyle(color: color, fontWeight: FontWeight.w600, fontSize: 12),
                        ),
                      ),
                    if (rep?.environment != null)
                      Text(s.channel(rep!.environment!), key: const Key('updateChannel'), style: muted),
                  ],
                ),
                const SizedBox(height: AppSpacing.sm),
                // the installed version: from the release the server runs (never from the updater's report)
                Text(s.currentVersion, style: muted),
                Text(
                  run?.version == null ? s.devRun : s.versionLine(run!.version!, run.build, run.shortCommit),
                  key: const Key('updateCurrentVersion'),
                  textDirection: TextDirection.ltr,
                  style: const TextStyle(fontWeight: FontWeight.w600, color: AppColors.textPrimary),
                ),
                if (run?.schema != null) Text(s.schemaLine(run!.schema!), style: muted),
                if (inst?.previousVersionDir != null && inst?.updatedAt != null)
                  Text(
                    s.lastUpdate(inst!.previousVersionDir!, _when(inst.updatedAt!), inst.updatedAutomatically),
                    key: const Key('updateLastUpdate'),
                    style: muted,
                  ),
                if (inst?.serverHold == true)
                  Padding(
                    padding: const EdgeInsets.only(top: AppSpacing.xs),
                    child: Text(s.holdWarning, style: const TextStyle(color: AppColors.danger)),
                  ),
                const SizedBox(height: AppSpacing.sm),
                if (!_loading && detail.isNotEmpty)
                  Text(detail, key: const Key('updateStatusDetail'), style: const TextStyle(color: AppColors.textSecondary)),
                if (rep != null && !_failed) ...[
                  if (rep.toVersionDir != null && rep.fromVersionDir != null)
                    Text(
                      s.target(rep.fromVersionDir!, rep.toVersionDir!, rep.toBuild),
                      key: const Key('updateTarget'),
                      style: const TextStyle(fontWeight: FontWeight.w600, color: AppColors.textPrimary),
                    ),
                  if (fraction != null) ...[
                    const SizedBox(height: AppSpacing.xs),
                    LinearProgressIndicator(key: const Key('updateDownloadProgress'), value: fraction),
                    Text(
                      s.downloaded(_bytes(rep.downloadedBytes!), _bytes(rep.totalBytes!), (fraction * 100).floor()),
                      key: const Key('updateDownloadText'),
                      style: muted,
                    ),
                  ] else if (rep.state.active) ...[
                    const SizedBox(height: AppSpacing.xs),
                    // no byte count for this step: an indeterminate bar (no invented percentage)
                    const LinearProgressIndicator(key: Key('updateBusyProgress')),
                  ],
                  if (rep.detail != null && rep.detail!.isNotEmpty)
                    Text(s.updaterDetail(rep.detail!), key: const Key('updateUpdaterDetail'), style: muted),
                  if (rep.nextCheckAt != null && !rep.state.active)
                    Text(s.nextCheck(_when(rep.nextCheckAt!)), key: const Key('updateNextCheck'), style: muted),
                  Text(s.reportedAgo(rep.ageSeconds), style: muted),
                  if (!rep.live) Text(s.notLive, key: const Key('updateNotLive'), style: const TextStyle(color: AppColors.warning)),
                ],
                if (postponed != null)
                  Text(
                    s.postponedUntil(_when(postponed), st?.postponedBy),
                    key: const Key('updatePostponed'),
                    style: const TextStyle(color: AppColors.warning),
                  ),
                if (_message != null)
                  Padding(
                    padding: const EdgeInsets.only(top: AppSpacing.xs),
                    child: Text(_message!, key: const Key('updateMessage'), style: const TextStyle(color: AppColors.textSecondary)),
                  ),
                const SizedBox(height: AppSpacing.sm),
                Wrap(
                  spacing: AppSpacing.sm,
                  runSpacing: AppSpacing.sm,
                  children: [
                    FilledButton.icon(
                      key: const Key('updateCheckNow'),
                      onPressed: canAct ? () => _act(widget.api.checkNow, done: s.checkRequested) : null,
                      icon: const Icon(Icons.system_update_alt_rounded, size: 18),
                      label: Text(s.checkNow),
                    ),
                    if (postponed == null)
                      OutlinedButton.icon(
                        key: const Key('updatePostpone'),
                        onPressed: canAct ? () => _act(() => widget.api.postpone(24)) : null,
                        icon: const Icon(Icons.schedule_rounded, size: 18),
                        label: Text(s.postpone),
                      )
                    else
                      OutlinedButton.icon(
                        key: const Key('updateResume'),
                        onPressed: canAct ? () => _act(widget.api.resume) : null,
                        icon: const Icon(Icons.play_arrow_rounded, size: 18),
                        label: Text(s.resume),
                      ),
                  ],
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(s.safetyNote, style: muted),
              ],
            ),
          ),
          IconButton(
            key: const Key('updateStatusRefresh'),
            tooltip: s.refresh,
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
    );
  }

  static IconData _iconFor(UpdaterState s) => switch (s) {
    UpdaterState.upToDate || UpdaterState.installed || UpdaterState.repaired || UpdaterState.resolved =>
      Icons.verified_outlined,
    UpdaterState.disabled => Icons.block_outlined,
    UpdaterState.downloading || UpdaterState.available => Icons.cloud_download_outlined,
    UpdaterState.verifying => Icons.fact_check_outlined,
    UpdaterState.installing => Icons.install_desktop_outlined,
    UpdaterState.waitingForSafeTime || UpdaterState.postponed => Icons.schedule_rounded,
    UpdaterState.rolledBack || UpdaterState.aborted => Icons.settings_backup_restore_rounded,
    UpdaterState.rejected || UpdaterState.needsAttention || UpdaterState.error => Icons.report_gmailerrorred_outlined,
    _ => Icons.system_update_alt_rounded,
  };

  static Color _colorFor(UpdaterState s) => switch (s) {
    UpdaterState.upToDate || UpdaterState.installed || UpdaterState.repaired || UpdaterState.resolved =>
      AppColors.success,
    UpdaterState.downloading || UpdaterState.available || UpdaterState.verifying || UpdaterState.installing ||
    UpdaterState.checking => AppColors.info,
    UpdaterState.waitingForSafeTime || UpdaterState.postponed || UpdaterState.rolledBack || UpdaterState.aborted ||
    UpdaterState.busy => AppColors.warning,
    UpdaterState.rejected || UpdaterState.needsAttention || UpdaterState.error => AppColors.danger,
    _ => AppColors.textSecondary,
  };

  static Color _softFor(UpdaterState s) => switch (_colorFor(s)) {
    AppColors.success => AppColors.successSoft,
    AppColors.info => AppColors.infoSoft,
    AppColors.warning => AppColors.warningSoft,
    AppColors.danger => AppColors.dangerSoft,
    _ => AppColors.background,
  };
}
