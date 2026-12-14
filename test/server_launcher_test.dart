import 'package:clixsell_pos/desktop/desktop_config.dart';
import 'package:clixsell_pos/desktop/server_launcher.dart';
import 'package:flutter_test/flutter_test.dart';

/// P-A1: getting a store server — reuse a running one, start the local one only when allowed,
/// never a duplicate, clear reasons when it fails.
class _Fake {
  _Fake({this.upAfterPolls, this.alreadyUp = false});

  /// The server answers after this many health checks following the start (null = never).
  final int? upAfterPolls;
  bool alreadyUp;
  int probes = 0;
  int pollsSinceStart = 0;
  final starts =
      <
        ({String exe, List<String> args, Map<String, String> env, String dir})
      >[];
  var time = DateTime(2026, 11, 30, 9);
  Object? startError;
  final existing = <String>{
    r'C:\App\runtime\bin\javaw.exe',
    r'C:\App\server\clixsell-backend.jar',
    r'C:\Data',
  };

  Future<bool> probe() async {
    probes++;
    if (alreadyUp) return true;
    if (starts.isEmpty) return false;
    pollsSinceStart++;
    return upAfterPolls != null && pollsSinceStart > upAfterPolls!;
  }

  ServerLauncher launcher(
    DesktopConfig config, {
    Map<String, String> parent = const {},
  }) => ServerLauncher(
    config: config,
    probe: probe,
    startProcess:
        ({
          required executable,
          required arguments,
          required environment,
          required workingDirectory,
        }) async {
          if (startError != null) throw startError!;
          starts.add((
            exe: executable,
            args: arguments,
            env: environment,
            dir: workingDirectory,
          ));
          return 4242;
        },
    fileExists: existing.contains,
    directoryExists: existing.contains,
    parentEnvironment: parent,
    startTimeout: const Duration(seconds: 120),
    pollInterval: const Duration(seconds: 1),
    delay: (d) async => time = time.add(d),
    now: () => time,
  );
}

DesktopConfig _storeServer({
  bool autoStart = true,
  String database = r'C:\Data\clixsell.db',
}) => DesktopConfig.parse(
  '{"mode":"store-server","serverUrl":"http://localhost:8080/api","server":{"autoStart":$autoStart,'
  '"database":"${database.replaceAll(r'\', r'\\')}","logFile":"C:/Data/logs/server.log",'
  '"arguments":["--clixsell.backup.dir=C:/Data/backups"]}}',
  directory: r'C:\App',
  windows: true,
);

void main() {
  test(
    'a server that already answers is used: nothing is started (no duplicate)',
    () async {
      final f = _Fake(alreadyUp: true);
      final phases = <LaunchPhase>[];
      final r = await f.launcher(_storeServer()).connect(onPhase: phases.add);
      expect(r.outcome, LaunchOutcome.alreadyRunning);
      expect(r.connected, isTrue);
      expect(f.starts, isEmpty);
      expect(phases, [LaunchPhase.checking]);
    },
  );

  test(
    'cashier computer (Mode B): never starts a server; waits a bounded 45 s for the main computer, then reports it unreachable',
    () async {
      final f = _Fake(upAfterPolls: 0);
      final config = DesktopConfig.parse(
        '{"mode":"cashier","serverUrl":"http://192.168.1.20:8080/api"}',
        directory: r'C:\App',
        windows: true,
      );
      final phases = <LaunchPhase>[];
      final r = await f.launcher(config).connect(onPhase: phases.add);
      expect(r.outcome, LaunchOutcome.unreachable);
      expect(r.waited, const Duration(seconds: 45));
      expect(f.starts, isEmpty);
      expect(f.probes, 1 + 45); // bounded: one check per second, then it stops
      expect(phases, [
        LaunchPhase.checking,
        LaunchPhase.waitingForMainComputer,
      ]);
    },
  );

  test(
    'store server without auto-start (Windows service): waits a bounded 3 minutes, then unreachable; nothing started',
    () async {
      final f = _Fake(upAfterPolls: 0);
      final phases = <LaunchPhase>[];
      final r = await f
          .launcher(_storeServer(autoStart: false))
          .connect(onPhase: phases.add);
      expect(r.outcome, LaunchOutcome.unreachable);
      expect(r.waited, const Duration(minutes: 3));
      expect(f.starts, isEmpty);
      expect(f.probes, 1 + 180);
      expect(phases, [LaunchPhase.checking, LaunchPhase.waitingForServer]);
    },
  );

  test(
    'store server with auto-start: starts the bundled server once, with the database and log, then connects',
    () async {
      final f = _Fake(upAfterPolls: 3);
      final phases = <LaunchPhase>[];
      final r = await f
          .launcher(
            _storeServer(),
            parent: {
              'PATH': r'C:\Windows',
              'clixsell_admin_password':
                  'leaked', // any case: Windows names ignore case
              'CLIXSELL_DB_CREATE': 'true',
              'CLIXSELL_DB_PATH': r'C:\Other\shop.db',
            },
          )
          .connect(onPhase: phases.add);
      expect(r.outcome, LaunchOutcome.startedByApp);
      expect(r.processId, 4242);
      expect(phases, [LaunchPhase.checking, LaunchPhase.starting]);
      expect(f.starts, hasLength(1));
      final s = f.starts.single;
      expect(s.exe, r'C:\App\runtime\bin\javaw.exe');
      expect(s.args, [
        '-jar',
        r'C:\App\server\clixsell-backend.jar',
        '--server.port=8080',
        r'--logging.file.name=C:\Data\logs\server.log',
        '--clixsell.backup.dir=C:/Data/backups',
      ]);
      expect(s.dir, r'C:\App\server');
      // the inherited environment is passed on WITHOUT a password, database creation or another database
      expect(s.env, {
        'PATH': r'C:\Windows',
        'CLIXSELL_DB_PATH': r'C:\Data\clixsell.db',
      });
    },
  );

  test(
    'a server that never answers: timeout, with the log file to read',
    () async {
      final f = _Fake(upAfterPolls: null);
      final launcher = f.launcher(_storeServer());
      final r = await launcher.connect();
      expect(r.outcome, LaunchOutcome.startFailed);
      expect(r.reason, StartFailure.timeout);
      expect(r.detail, r'C:\Data\logs\server.log');
      expect(f.starts, hasLength(1));
      // after the time-out the next "Try again" may start it again (the server's own lock refuses a
      // real duplicate); within the time-out it only waits — see the next test
    },
  );

  test(
    '"Try again" after a time-out waits for the server the app already started; later it may start again',
    () async {
      final f = _Fake(
        upAfterPolls: 150,
      ); // slower than the 120 s time-out (e.g. a large database)
      final launcher = f.launcher(_storeServer());
      final first = await launcher.connect();
      expect(first.reason, StartFailure.timeout);
      expect(f.starts, hasLength(1));
      final phases = <LaunchPhase>[];
      final second = await launcher.connect(onPhase: phases.add);
      expect(second.outcome, LaunchOutcome.startedByApp);
      expect(f.starts, hasLength(1)); // no second server process
      expect(phases, [LaunchPhase.checking, LaunchPhase.starting]);

      // a server that died: after the grace period "Try again" starts it again
      final g = _Fake(upAfterPolls: null);
      final l2 = g.launcher(_storeServer());
      await l2.connect(); // 120 s
      g.time = g.time.add(const Duration(minutes: 10));
      await l2.connect();
      expect(g.starts, hasLength(2));
    },
  );

  test(
    'missing Java, missing server program or missing database folder: nothing is started',
    () async {
      for (final (missing, reason) in [
        (r'C:\App\runtime\bin\javaw.exe', StartFailure.javaMissing),
        (r'C:\App\server\clixsell-backend.jar', StartFailure.jarMissing),
        (r'C:\Data', StartFailure.databaseFolderMissing),
      ]) {
        final f = _Fake(upAfterPolls: 0)..existing.remove(missing);
        final r = await f.launcher(_storeServer()).connect();
        expect(r.outcome, LaunchOutcome.startFailed, reason: missing);
        expect(r.reason, reason);
        expect(r.detail, isNotNull);
        expect(f.starts, isEmpty, reason: missing);
      }
    },
  );

  test(
    'Windows refuses to start the process: reported with its message',
    () async {
      final f = _Fake(upAfterPolls: 0)
        ..startError = Exception('Access is denied');
      final r = await f.launcher(_storeServer()).connect();
      expect(r.outcome, LaunchOutcome.startFailed);
      expect(r.reason, StartFailure.processError);
      expect(r.detail, contains('Access is denied'));
    },
  );

  test(
    'server comes back later: a new connect finds it running and starts nothing',
    () async {
      final f = _Fake(upAfterPolls: 0);
      final launcher = f.launcher(_storeServer());
      expect((await launcher.connect()).outcome, LaunchOutcome.startedByApp);
      f.alreadyUp = true;
      expect((await launcher.connect()).outcome, LaunchOutcome.alreadyRunning);
      expect(f.starts, hasLength(1));
    },
  );
}
