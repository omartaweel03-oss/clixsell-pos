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
enum LaunchPhase { checking, starting }

/// How getting a server ended.
enum LaunchOutcome {
  /// A server already answered (started by Windows, another cashier's computer, or earlier).
  alreadyRunning,

  /// This app started the local server and it now answers.
  startedByApp,

  /// No server answers and this computer may not start one (cashier computer, or no auto-start).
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
  const LaunchResult(this.outcome, {this.reason, this.detail, this.processId});

  final LaunchOutcome outcome;
  final StartFailure? reason;

  /// Technical detail for support (a missing path, the operating system's error, the log file).
  final String? detail;

  /// The server process started by the app (null when none was started or it is unknown).
  final int? processId;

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
/// 3. Otherwise reports clearly what is wrong; the start screen offers "Try again".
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
  final Future<void> Function(Duration) _delay;
  final DateTime Function() _now;

  /// When this app instance last started the server that has not answered yet.
  DateTime? _startedAt;

  Future<LaunchResult> connect({
    void Function(LaunchPhase phase)? onPhase,
  }) async {
    onPhase?.call(LaunchPhase.checking);
    if (await probe()) {
      return const LaunchResult(LaunchOutcome.alreadyRunning);
    }
    if (!config.canStartServer) {
      return const LaunchResult(LaunchOutcome.unreachable);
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
