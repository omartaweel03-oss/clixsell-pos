import 'dart:async';

import 'desktop_config.dart';

/// Does the ClixSell server at the configured address answer `GET /api/health` with `UP`?
typedef ServerProbe = Future<bool> Function();

/// Starts the server process WITHOUT a console window and without tying it to the app: closing
/// the app must not stop a server other cashiers use. [environment] is the COMPLETE environment of
/// the new process (nothing else is inherited). Returns the process id when known.
typedef ServerProcessStarter =
    Future<int?> Function({
      required String executable,
      required List<String> arguments,
      required Map<String, String> environment,
      required String workingDirectory,
    });

/// What the app is doing while it gets a server, shown on the start screen.
enum LaunchPhase {
  /// The first health check.
  checking,

  /// This app started the local server and waits for it.
  starting,

  /// Store's main computer: Windows starts the store server (service ClixSellServer); the app waits for it.
  waitingForServer,

  /// Cashier computer: waiting for the store's main computer to answer.
  waitingForMainComputer,
}

/// How getting a server ended.
enum LaunchOutcome {
  /// A server answered (started by Windows, another cashier's computer, or earlier) — at once or
  /// after the app waited for it ([LaunchResult.waited]).
  alreadyRunning,

  /// This app started the local server and it now answers.
  startedByApp,

  /// No server answered within the waiting time and this computer may not start one (cashier
  /// computer, or the store server is a Windows service).
  unreachable,

  /// The app tried to start the local server and it did not come up (see [LaunchResult.reason]).
  startFailed,
}

/// Why starting the local server failed.
enum StartFailure {
  javaMissing,
  jarMissing,
  databaseFolderMissing,
  processError,
  timeout,
}

class LaunchResult {
  const LaunchResult(
    this.outcome, {
    this.reason,
    this.detail,
    this.processId,
    this.waited,
  });

  final LaunchOutcome outcome;
  final StartFailure? reason;

  /// Technical detail for support (a missing path, the operating system's error, the log file).
  final String? detail;

  /// The server process started by the app (null when none was started or it is unknown).
  final int? processId;

  /// How long the app waited for a server started by someone else (null: it did not wait).
  final Duration? waited;

  bool get connected =>
      outcome == LaunchOutcome.alreadyRunning ||
      outcome == LaunchOutcome.startedByApp;
}

/// Gets the app a working ClixSell server (P-A1 prototype of the Mode A / Mode B connection).
///
/// 1. Asks the configured address first. A server that answers is used as it is — the app never
///    starts a second one (and the server's own database lock refuses a duplicate anyway).
/// 2. Only on the store's main computer, and only when the configuration allows it, starts the
///    local server (bundled Java, no console window), then waits for it to answer.
/// 3. When Windows (the store server service) or the store's main computer provides the server, waits
///    for it with bounded health checks — the server may still be starting after Windows started
///    (real Windows test 2026-12-14). Never starts a server there.
/// 4. Otherwise reports clearly what is wrong; the start screen offers "Try again".
///
/// It never deletes, creates or changes a database: the database path is passed to the server,
/// whose existing guard decides whether the file may be used.
class ServerLauncher {
  ServerLauncher({
    required this.config,
    required this.probe,
    required this.startProcess,
    required this.fileExists,
    required this.directoryExists,
    this.parentEnvironment = const {},
    this.startTimeout = const Duration(seconds: 120),
    this.pollInterval = const Duration(seconds: 1),
    this.restartGrace = const Duration(minutes: 10),
    this.serviceStartTimeout = const Duration(minutes: 3),
    this.mainComputerTimeout = const Duration(seconds: 45),
    Future<void> Function(Duration)? delay,
    DateTime Function()? now,
  }) : _delay = delay ?? ((d) => Future<void>.delayed(d)),
       _now = now ?? DateTime.now;

  final DesktopConfig config;
  final ServerProbe probe;
  final ServerProcessStarter startProcess;
  final bool Function(String path) fileExists;
  final bool Function(String path) directoryExists;

  /// The app's own environment, passed on to the server minus [removedVariables].
  final Map<String, String> parentEnvironment;

  /// How long a starting server may take (Spring Boot, database checks and migrations).
  final Duration startTimeout;
  final Duration pollInterval;

  /// After this app started the server, "Try again" within this time waits for THAT server again
  /// (it may still be checking or migrating a large database) instead of starting another one.
  final Duration restartGrace;

  /// Store's main computer whose server is the Windows service: how long the app waits for it. Covers a
  /// slow first start after Windows started (database checks) and installations made before the service
  /// started with Windows at once (about two minutes of "delayed start").
  final Duration serviceStartTimeout;

  /// Cashier computer: how long the app waits for the store's main computer before it reports it.
  final Duration mainComputerTimeout;
  final Future<void> Function(Duration) _delay;
  final DateTime Function() _now;

  /// When this app instance last started the server that has not answered yet.
  DateTime? _startedAt;

  Future<LaunchResult> connect({
    void Function(LaunchPhase phase)? onPhase,
    void Function(Duration waited)? onWaiting,
  }) async {
    onPhase?.call(LaunchPhase.checking);
    if (await probe()) {
      return const LaunchResult(LaunchOutcome.alreadyRunning);
    }
    if (!config.canStartServer) {
      return _waitForOthers(onPhase, onWaiting);
    }
    final server = config.server!;
    final pending = _startedAt;
    if (pending != null && _now().difference(pending) < restartGrace) {
      // started recently by this app and still not answering: wait for it again, start nothing
      onPhase?.call(LaunchPhase.starting);
      return _waitForServer(server, _now(), null);
    }
    if (!fileExists(server.java)) {
      return LaunchResult(
        LaunchOutcome.startFailed,
        reason: StartFailure.javaMissing,
        detail: server.java,
      );
    }
    if (!fileExists(server.jar)) {
      return LaunchResult(
        LaunchOutcome.startFailed,
        reason: StartFailure.jarMissing,
        detail: server.jar,
      );
    }
    final folder = _parent(server.database);
    if (folder.isEmpty || !directoryExists(folder)) {
      return LaunchResult(
        LaunchOutcome.startFailed,
        reason: StartFailure.databaseFolderMissing,
        detail: server.database,
      );
    }

    onPhase?.call(LaunchPhase.starting);
    final int? pid;
    try {
      pid = await startProcess(
        executable: server.java,
        arguments: serverArguments(server),
        environment: serverEnvironment(server, parentEnvironment),
        workingDirectory: server.workingDirectory ?? _parent(server.jar),
      );
    } catch (e) {
      return LaunchResult(
        LaunchOutcome.startFailed,
        reason: StartFailure.processError,
        detail: '$e',
      );
    }
    _startedAt = _now();
    return _waitForServer(server, _startedAt!, pid);
  }

  /// The server is started by someone else: the Windows service on this computer (store server) or
  /// the store's main computer (cashier). Health checks every [pollInterval], at most for
  /// [serviceStartTimeout] / [mainComputerTimeout]; nothing is started, no request but GET /health.
  Future<LaunchResult> _waitForOthers(
    void Function(LaunchPhase phase)? onPhase,
    void Function(Duration waited)? onWaiting,
  ) async {
    final local = config.mode == DesktopMode.storeServer;
    onPhase?.call(
      local ? LaunchPhase.waitingForServer : LaunchPhase.waitingForMainComputer,
    );
    final limit = local ? serviceStartTimeout : mainComputerTimeout;
    final started = _now();
    var waited = Duration.zero;
    while (waited < limit) {
      await _delay(pollInterval);
      waited = _now().difference(started);
      onWaiting?.call(waited);
      if (await probe()) {
        return LaunchResult(LaunchOutcome.alreadyRunning, waited: waited);
      }
    }
    return LaunchResult(LaunchOutcome.unreachable, waited: waited);
  }

  Future<LaunchResult> _waitForServer(
    LocalServerSettings server,
    DateTime startedAt,
    int? pid,
  ) async {
    while (_now().difference(startedAt) < startTimeout) {
      await _delay(pollInterval);
      if (await probe()) {
        _startedAt = null;
        return LaunchResult(LaunchOutcome.startedByApp, processId: pid);
      }
    }
    // _startedAt stays set: see [restartGrace]
    return LaunchResult(
      LaunchOutcome.startFailed,
      reason: StartFailure.timeout,
      detail: server.logFile,
      processId: pid,
    );
  }

  /// `-jar <jar> --server.port=<port> [--logging.file.name=<log>] <extra arguments>`.
  static List<String> serverArguments(LocalServerSettings server) => [
    '-jar',
    server.jar,
    '--server.port=${server.port}',
    if (server.logFile != null) '--logging.file.name=${server.logFile}',
    ...server.arguments,
  ];

  /// Never passed on from the computer's environment to a server the app starts: an admin
  /// password, permission to create a database, or another database path. They are REMOVED, not
  /// set to empty (an empty value would override the server's own defaults).
  static const removedVariables = {
    'CLIXSELL_ADMIN_PASSWORD',
    'CLIXSELL_DB_CREATE',
    'CLIXSELL_DB_PATH',
  };

  /// The app's environment without [removedVariables] (names compared ignoring case, as on
  /// Windows), plus the configured variables and the database path.
  static Map<String, String> serverEnvironment(
    LocalServerSettings server,
    Map<String, String> parent,
  ) => {
    for (final e in parent.entries)
      if (!removedVariables.contains(e.key.toUpperCase())) e.key: e.value,
    ...server.environment,
    'CLIXSELL_DB_PATH': server.database,
  };

  static String _parent(String path) {
    final i = path.lastIndexOf(RegExp(r'[\\/]'));
    if (i <= 0) return '';
    // keep "C:\" for a file directly on a drive
    return path.substring(0, i == 2 && path[1] == ':' ? 3 : i);
  }
}
