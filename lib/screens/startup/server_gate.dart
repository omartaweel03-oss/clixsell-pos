import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import '../../desktop/desktop_config.dart';
import '../../desktop/desktop_startup_types.dart';
import '../../desktop/server_launcher.dart';
import '../../l10n/startup_strings.dart';
import '../../theme/app_theme.dart';

/// Desktop app start (P-A1): gets a working store server, then shows the normal ClixSell app.
///
/// The cashier only clicks the ClixSell POS icon. This screen shows what is happening ("Connecting…",
/// "Starting the store server…") and, when there is no server, a plain explanation and "Try again".
/// Once the server answers, [builder] builds the unchanged app for its address.
class ServerGate extends StatefulWidget {
  const ServerGate({
    super.key,
    required this.startup,
    required this.builder,
    this.locale,
  });

  final DesktopStartup startup;
  final Widget Function(DesktopConfig config) builder;
  final Locale? locale;

  @override
  State<ServerGate> createState() => _ServerGateState();
}

class _ServerGateState extends State<ServerGate> {
  LaunchPhase? _phase = LaunchPhase.checking;
  LaunchResult? _result;
  bool _ready = false;
  Widget? _app;

  @override
  void initState() {
    super.initState();
    if (widget.startup.error == null) _connect();
  }

  Future<void> _connect() async {
    setState(() {
      _phase = LaunchPhase.checking;
      _result = null;
    });
    final result = await widget.startup.launcher!.connect(
      onPhase: (phase) {
        if (mounted) setState(() => _phase = phase);
      },
    );
    if (!mounted) return;
    setState(() {
      _phase = null;
      _result = result;
      _ready = result.connected;
    });
  }

  @override
  Widget build(BuildContext context) {
    // built once: the app (and its connection) must not be recreated if this widget rebuilds
    if (_ready) return _app ??= widget.builder(widget.startup.config!);
    return MaterialApp(
      title: 'ClixSell POS',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      locale: widget.locale ?? const Locale('en'),
      supportedLocales: const [Locale('en'), Locale('ar')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: Builder(builder: (context) => _screen(context)),
    );
  }

  Widget _screen(BuildContext context) {
    final s = StartupStrings.of(context);
    final startup = widget.startup;
    final config = startup.config;
    final List<Widget> body;
    if (startup.error != null) {
      body = _problem(
        s,
        s.configErrorTitle,
        s.configErrorBody,
        details: [
          (s.details, startup.error!),
          (s.lookedIn, startup.configPaths.join('\n')),
        ],
        retry: false,
      );
    } else if (_phase != null) {
      body = [
        const SizedBox(
          width: 36,
          height: 36,
          child: CircularProgressIndicator(strokeWidth: 3),
        ),
        const SizedBox(height: AppSpacing.lg),
        Text(
          _phase == LaunchPhase.starting ? s.starting : s.checking,
          key: const Key('serverGateMessage'),
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 16, color: AppColors.textSecondary),
        ),
      ];
    } else {
      final result = _result!;
      final address = (s.address, config!.serverUrl);
      final file = config.source == null
          ? null
          : (s.settingsFile, config.source!);
      body = switch (result.outcome) {
        LaunchOutcome.unreachable when config.mode == DesktopMode.cashier =>
          _problem(
            s,
            s.cashierUnreachableTitle,
            s.cashierUnreachableBody,
            details: [address, ?file],
          ),
        LaunchOutcome.unreachable => _problem(
          s,
          s.serverNotRunningTitle,
          s.serverNotRunningBody,
          details: [address, ?file],
        ),
        _ when result.reason == StartFailure.timeout => _problem(
          s,
          s.timeoutTitle,
          s.timeoutBody,
          details: [
            address,
            if (result.detail != null) (s.logFile, result.detail!),
          ],
        ),
        _ => _problem(
          s,
          switch (result.reason) {
            StartFailure.javaMissing => s.javaMissing,
            StartFailure.jarMissing => s.jarMissing,
            StartFailure.databaseFolderMissing => s.databaseFolderMissing,
            _ => s.processError,
          },
          s.notStartedBody,
          details: [
            if (result.detail != null) (s.details, result.detail!),
            ?file,
          ],
        ),
      };
    }
    return Scaffold(
      key: const Key('serverGate'),
      backgroundColor: AppColors.background,
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(AppSpacing.xl),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 64,
                  height: 64,
                  decoration: BoxDecoration(
                    color: AppColors.primary,
                    borderRadius: BorderRadius.circular(AppSpacing.radiusLg),
                  ),
                  child: const Icon(
                    Icons.point_of_sale_rounded,
                    color: Colors.white,
                    size: 36,
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                const Text(
                  'ClixSell POS',
                  style: TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w800,
                    color: AppColors.textPrimary,
                  ),
                ),
                const SizedBox(height: AppSpacing.xl),
                ...body,
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _problem(
    StartupStrings s,
    String title,
    String text, {
    required List<(String, String)> details,
    bool retry = true,
  }) => [
    const Icon(Icons.error_outline_rounded, color: AppColors.danger, size: 40),
    const SizedBox(height: AppSpacing.md),
    Text(
      title,
      key: const Key('serverGateTitle'),
      textAlign: TextAlign.center,
      style: const TextStyle(
        fontSize: 18,
        fontWeight: FontWeight.w700,
        color: AppColors.textPrimary,
      ),
    ),
    const SizedBox(height: AppSpacing.sm),
    Text(
      text,
      textAlign: TextAlign.center,
      style: const TextStyle(fontSize: 14, color: AppColors.textSecondary),
    ),
    const SizedBox(height: AppSpacing.lg),
    for (final (label, value) in details)
      Padding(
        padding: const EdgeInsets.only(bottom: AppSpacing.sm),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.all(AppSpacing.md),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(AppSpacing.radiusSm),
            border: Border.all(color: AppColors.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.textSecondary,
                ),
              ),
              const SizedBox(height: 2),
              // paths and addresses are always left to right, also in Arabic
              Directionality(
                textDirection: TextDirection.ltr,
                child: SelectableText(
                  value,
                  style: const TextStyle(fontSize: 13),
                ),
              ),
            ],
          ),
        ),
      ),
    if (retry) ...[
      const SizedBox(height: AppSpacing.md),
      FilledButton.icon(
        key: const Key('serverGateRetry'),
        onPressed: _connect,
        icon: const Icon(Icons.refresh_rounded),
        label: Text(s.retry),
      ),
    ],
  ];
}
