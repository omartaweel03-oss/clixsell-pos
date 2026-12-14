import 'dart:async';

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
/// "Starting ClixSell…") and waits by itself while Windows or the store's main computer starts the
/// server (bounded; real Windows test 2026-12-14). Only when no server answered within that time does it
/// show a plain explanation and "Try again" — and it keeps checking quietly for a while, continuing by
/// itself when the server answers. Once the server answers, [builder] builds the unchanged app for its
/// address. It never signs anyone in: it only asks GET /health.
class ServerGate extends StatefulWidget {
  const ServerGate({
    super.key,
    required this.startup,
    required this.builder,
    this.locale,
    this.recheckInterval = const Duration(seconds: 10),
    this.maxRechecks = 30,
  });

  final DesktopStartup startup;
  final Widget Function(DesktopConfig config) builder;
  final Locale? locale;

  /// After a failure: how often the screen checks again by itself, and how often at most (bounded:
  /// 30 × 10 s = 5 minutes; then only "Try again").
  final Duration recheckInterval;
  final int maxRechecks;

  @override
  State<ServerGate> createState() => _ServerGateState();
}

class _ServerGateState extends State<ServerGate> {
  LaunchPhase? _phase = LaunchPhase.checking;
  LaunchResult? _result;
  bool _ready = false;
  Widget? _app;
  Duration _waited = Duration.zero;
  Timer? _recheck;
  int _rechecksLeft = 0;
  bool _rechecking = false;

  /// Waiting this long makes the screen explain that a first start can take a few minutes.
  static const _slowAfter = Duration(seconds: 20);

  @override
  void initState() {
    super.initState();
    if (widget.startup.error == null) _connect();
  }

  @override
  void dispose() {
    _recheck?.cancel();
    super.dispose();
  }

  Future<void> _connect() async {
    _stopRechecks();
    setState(() {
      _phase = LaunchPhase.checking;
      _result = null;
      _waited = Duration.zero;
    });
    final result = await widget.startup.launcher!.connect(
      onPhase: (phase) {
        if (mounted) setState(() => _phase = phase);
      },
      onWaiting: (waited) {
        if (mounted && waited.inSeconds != _waited.inSeconds) {
          setState(() => _waited = waited);
        }
      },
    );
    if (!mounted) return;
    setState(() {
      _phase = null;
      _result = result;
      _ready = result.connected;
    });
    if (!result.connected && _serverMayStillCome(result)) _startRechecks();
  }

  /// A server that did not answer YET (not a broken installation): worth checking again by itself.
  static bool _serverMayStillCome(LaunchResult r) =>
      r.outcome == LaunchOutcome.unreachable ||
      r.reason == StartFailure.timeout;

  void _startRechecks() {
    _rechecksLeft = widget.maxRechecks;
    if (_rechecksLeft <= 0) return;
    _recheck = Timer.periodic(widget.recheckInterval, (_) => _recheckOnce());
  }

  void _stopRechecks() {
    _recheck?.cancel();
    _recheck = null;
    _rechecksLeft = 0;
  }

  Future<void> _recheckOnce() async {
    if (_rechecking || _ready) return;
    _rechecking = true;
    final up = await widget.startup.launcher!.probe();
    _rechecking = false;
    if (!mounted || _recheck == null) return;
    if (up) {
      _stopRechecks();
      setState(() {
        _result = const LaunchResult(LaunchOutcome.alreadyRunning);
        _ready = true;
      });
    } else if (--_rechecksLeft <= 0) {
      _stopRechecks();
      setState(() {}); // the "keeps checking" note goes away; "Try again" stays
    }
  }

  String _phaseText(StartupStrings s) => switch (_phase!) {
    LaunchPhase.checking => s.checking,
    LaunchPhase.starting => s.starting,
    LaunchPhase.waitingForServer => s.startingClixSell,
    LaunchPhase.waitingForMainComputer => s.connectingMainComputer,
  };

  String? _slowText(StartupStrings s) {
    if (_waited < _slowAfter) return null;
    return switch (_phase) {
      LaunchPhase.waitingForServer => s.stillStarting,
      LaunchPhase.waitingForMainComputer => s.stillConnectingMainComputer,
      _ => null,
    };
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
          _phaseText(s),
          key: const Key('serverGateMessage'),
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 16, color: AppColors.textSecondary),
        ),
        if (_slowText(s) case final slow?) ...[
          const SizedBox(height: AppSpacing.sm),
          Text(
            slow,
            key: const Key('serverGateSlow'),
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 13,
              color: AppColors.textSecondary,
            ),
          ),
        ],
      ];
    } else {
      final result = _result!;
      final address = (s.address, config!.serverUrl);
      final file = config.source == null
          ? null
          : (s.settingsFile, config.source!);
      final waited = result.waited == null
          ? null
          : (s.waitedFor, s.seconds(result.waited!.inSeconds));
      body = switch (result.outcome) {
        LaunchOutcome.unreachable when config.mode == DesktopMode.cashier =>
          _problem(
            s,
            s.cashierUnreachableTitle,
            s.cashierUnreachableBody,
            details: [address, ?waited, ?file],
          ),
        LaunchOutcome.unreachable => _problem(
          s,
          s.serverNotRunningTitle,
          s.serverNotRunningBody,
          details: [address, ?waited, ?file],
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
      if (_recheck != null) ...[
        const SizedBox(height: AppSpacing.sm),
        Text(
          s.keepsChecking,
          key: const Key('serverGateAutoRecheck'),
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
        ),
      ],
    ],
  ];
}
