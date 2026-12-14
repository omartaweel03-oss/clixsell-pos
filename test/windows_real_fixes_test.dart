import 'dart:io';

import 'package:clixsell_pos/config/api_config.dart';
import 'package:clixsell_pos/desktop/desktop_config.dart';
import 'package:clixsell_pos/desktop/desktop_startup_types.dart';
import 'package:clixsell_pos/desktop/server_launcher.dart';
import 'package:clixsell_pos/main.dart';
import 'package:clixsell_pos/screens/startup/server_gate.dart';
import 'package:clixsell_pos/services/api_http.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/fake_product_backend.dart';

/// Real Windows 11 test of 2026-12-14 (TEST BUILD 66c2910):
///  FIX-2: after a Windows restart the app said "The ClixSell server is not running on this computer" at once
///         (one health check; the server is a Windows service that was still starting) and the first sign-in
///         failed with a connection error. The app now waits for the server by itself (bounded), continues to
///         the login screen when it answers, keeps checking quietly after a genuine failure, and never sends a
///         sign-in again by itself.
///  FIX-1: MSVCP140.dll / VCRUNTIME140_1.dll missing on a clean Windows (guards of the release tooling below).
const _service =
    '{"mode":"store-server","serverUrl":"http://127.0.0.1:8080/api","server":{"autoStart":false}}';
const _cashier =
    '{"mode":"cashier","serverUrl":"http://192.168.1.20:8080/api"}';

/// A store server whose answer the test controls. A process start is a test failure: in both modes the
/// server belongs to someone else (Windows service / the main computer).
class _Server {
  bool up = false;
  int probes = 0;
  int starts = 0;

  Future<bool> probe() async {
    probes++;
    return up;
  }
}

/// A launcher whose waiting runs on the test's fake time (FakeAsync in widget tests, instant in unit tests).
ServerLauncher _launcher(
  DesktopConfig config,
  _Server server, {
  bool instant = false,
}) {
  var clock = DateTime(2026, 12, 14, 9);
  return ServerLauncher(
    config: config,
    probe: server.probe,
    startProcess:
        ({
          required executable,
          required arguments,
          required environment,
          required workingDirectory,
        }) async {
          server.starts++;
          throw StateError('no server may be started here');
        },
    fileExists: (_) => true,
    directoryExists: (_) => true,
    delay: (d) async {
      if (!instant) await Future<void>.delayed(d);
      clock = clock.add(d);
    },
    now: () => clock,
  );
}

DesktopConfig _config(String json) => DesktopConfig.parse(
  json,
  directory: r'C:\Program Files\ClixSell\current\app',
  windows: true,
  source: r'C:\ProgramData\ClixSell\config\clixsell-client.json',
);

DesktopStartup _startup(String json, _Server server) {
  final config = _config(json);
  return DesktopStartup(
    configPaths: const [r'C:\ProgramData\ClixSell\config\clixsell-client.json'],
    config: config,
    launcher: _launcher(config, server),
  );
}

Future<void> _pumpGate(
  WidgetTester tester,
  DesktopStartup startup, {
  Locale? locale,
}) async {
  tester.view.physicalSize = const Size(1366, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final backend = FakeProductBackend();
  await tester.pumpWidget(
    ServerGate(
      startup: startup,
      locale: locale,
      builder: (config) =>
          ClixSellApp(http: backend.newHttp(), initialLocale: locale),
    ),
  );
  await tester.pump();
}

String _read(String path) => File(path).readAsStringSync();

void main() {
  group('FIX-2 start-up readiness: the launcher', () {
    test(
      'store server (Windows service still starting): waits, connects when it answers, starts nothing',
      () async {
        final server = _Server();
        final launcher = _launcher(_config(_service), server, instant: true);
        final waits = <int>[];
        final phases = <LaunchPhase>[];
        var calls = 0;
        final r = await launcher.connect(
          onPhase: phases.add,
          onWaiting: (w) {
            waits.add(w.inSeconds);
            if (++calls == 37) {
              server.up = true; // the service answers after 37 s
            } // the service answers after 37 s
          },
        );
        expect(r.outcome, LaunchOutcome.alreadyRunning);
        expect(r.connected, isTrue);
        expect(r.waited, const Duration(seconds: 37));
        expect(server.starts, 0);
        expect(server.probes, 1 + 37);
        expect(waits.take(3), [1, 2, 3]);
        expect(phases, [LaunchPhase.checking, LaunchPhase.waitingForServer]);
      },
    );

    test(
      'cashier: the main computer answers after 10 s: connected, nothing started on the cashier computer',
      () async {
        final server = _Server();
        var calls = 0;
        final r = await _launcher(_config(_cashier), server, instant: true)
            .connect(
              onWaiting: (_) {
                if (++calls == 10) server.up = true;
              },
            );
        expect(r.outcome, LaunchOutcome.alreadyRunning);
        expect(r.waited, const Duration(seconds: 10));
        expect(server.starts, 0);
      },
    );

    test('a server that answers at once is used without any waiting', () async {
      final server = _Server()..up = true;
      final r = await _launcher(
        _config(_service),
        server,
        instant: true,
      ).connect();
      expect(r.outcome, LaunchOutcome.alreadyRunning);
      expect(r.waited, isNull);
      expect(server.probes, 1);
    });
  });

  group('FIX-2 start-up readiness: the start screen', () {
    testWidgets(
      'after a Windows restart: "Starting ClixSell…", then the login screen by itself (no Try again)',
      (tester) async {
        final server = _Server();
        await _pumpGate(tester, _startup(_service, server));
        expect(find.text('Starting ClixSell…'), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        expect(find.byKey(const Key('serverGateRetry')), findsNothing);
        expect(find.byIcon(Icons.point_of_sale_rounded), findsOneWidget);

        await tester.pump(const Duration(seconds: 25));
        expect(find.text('Starting ClixSell…'), findsOneWidget);
        expect(find.byKey(const Key('serverGateSlow')), findsOneWidget);
        expect(find.byKey(const Key('serverGateRetry')), findsNothing);

        server.up = true; // Windows finished starting the service
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('loginUsername')), findsOneWidget);
        expect(find.byKey(const Key('serverGate')), findsNothing);
        expect(server.starts, 0);
      },
    );

    testWidgets(
      'server genuinely unavailable: clear message after a bounded wait, Try again, and it continues by itself later',
      (tester) async {
        final server = _Server();
        await _pumpGate(tester, _startup(_service, server));
        await tester.pump(const Duration(minutes: 3, seconds: 1));
        await tester.pump();
        expect(
          find.text('The ClixSell server is not running on this computer'),
          findsOneWidget,
        );
        expect(find.text('180 seconds'), findsOneWidget);
        expect(find.byKey(const Key('serverGateRetry')), findsOneWidget);
        expect(find.byKey(const Key('serverGateAutoRecheck')), findsOneWidget);

        server.up = true; // e.g. the administrator started the service
        await tester.pump(const Duration(seconds: 10));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('loginUsername')), findsOneWidget);
        expect(server.starts, 0);
      },
    );

    testWidgets(
      'the quiet re-checks are bounded (30 × 10 s), then only Try again; Try again waits again',
      (tester) async {
        final server = _Server();
        await _pumpGate(tester, _startup(_service, server));
        await tester.pump(const Duration(minutes: 3, seconds: 1));
        await tester.pump();
        final before = server.probes;
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(seconds: 10));
        }
        expect(server.probes - before, 30);
        expect(find.byKey(const Key('serverGateAutoRecheck')), findsNothing);
        await tester.pump(const Duration(minutes: 5));
        expect(server.probes - before, 30, reason: 'no checks after the limit');

        await tester.tap(find.byKey(const Key('serverGateRetry')));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('Starting ClixSell…'), findsOneWidget);
        server.up = true;
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('loginUsername')), findsOneWidget);
      },
    );

    testWidgets('Arabic: "جارٍ تشغيل ClixSell…", right to left', (
      tester,
    ) async {
      final server = _Server();
      await _pumpGate(
        tester,
        _startup(_service, server),
        locale: const Locale('ar'),
      );
      expect(find.text('جارٍ تشغيل ClixSell…'), findsOneWidget);
      expect(
        Directionality.of(
          tester.element(find.byKey(const Key('serverGateMessage'))),
        ),
        TextDirection.rtl,
      );
      await tester.pump(const Duration(seconds: 25));
      expect(
        find.textContaining('ما زال Windows يشغّل خادم ClixSell'),
        findsOneWidget,
      );
      server.up = true;
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('loginUsername')), findsOneWidget);
    });

    testWidgets(
      'cashier computer: waits for the main computer (no local server started), then a clear message',
      (tester) async {
        final server = _Server();
        await _pumpGate(tester, _startup(_cashier, server));
        expect(
          find.text('Connecting to the store\'s main computer…'),
          findsOneWidget,
        );
        await tester.pump(const Duration(seconds: 46));
        await tester.pump();
        expect(
          find.text('Cannot reach the store\'s main computer'),
          findsOneWidget,
        );
        expect(find.text('45 seconds'), findsOneWidget);
        expect(server.starts, 0);
        // unmount: the quiet re-checks stop with the screen
        await tester.pumpWidget(const SizedBox());
      },
    );
  });

  group('FIX-2 sign-in', () {
    Future<void> signIn(WidgetTester tester) async {
      await tester.enterText(find.byKey(const Key('loginUsername')), 'admin');
      await tester.enterText(
        find.byKey(const Key('loginPassword')),
        'Store-Pass-1',
      );
      await tester.tap(find.byKey(const Key('loginButton')));
    }

    testWidgets(
      'server not reachable at sign-in: clear message, the sign-in is NOT sent again by itself',
      (tester) async {
        var logins = 0;
        final client = MockClient((request) async {
          if (request.url.path == '/api/auth/login') logins++;
          throw http.ClientException('Connection refused');
        });
        await tester.pumpWidget(
          ClixSellApp(
            http: ApiHttp(client: client, baseUrl: 'http://127.0.0.1:8080/api'),
          ),
        );
        await tester.pumpAndSettle();
        await signIn(tester);
        await tester.pumpAndSettle();
        expect(
          find.textContaining('ClixSell could not reach its server'),
          findsOneWidget,
        );
        await tester.pump(const Duration(minutes: 2));
        expect(logins, 1);
      },
    );

    testWidgets(
      'a slow first sign-in (30 s, cold server) is answered, not reported as a connection error',
      (tester) async {
        expect(
          ApiConfig.loginTimeout,
          greaterThanOrEqualTo(const Duration(seconds: 45)),
        );
        var logins = 0;
        final client = MockClient((request) async {
          if (request.url.path != '/api/auth/login') {
            return http.Response('{}', 200);
          }
          logins++;
          await Future<void>.delayed(const Duration(seconds: 30));
          return http.Response(
            '{"code":"INVALID_CREDENTIALS","message":"Wrong username or password"}',
            401,
          );
        });
        await tester.pumpWidget(
          ClixSellApp(
            http: ApiHttp(client: client, baseUrl: 'http://127.0.0.1:8080/api'),
          ),
        );
        await tester.pumpAndSettle();
        await signIn(tester);
        await tester.pump(const Duration(seconds: 31));
        await tester.pumpAndSettle();
        expect(
          find.textContaining('ClixSell could not reach its server'),
          findsNothing,
        );
        expect(find.byKey(const Key('loginMessage')), findsOneWidget);
        expect(logins, 1);
      },
    );
  });

  group('FIX-2 server side and Windows service (guards)', () {
    test(
      'health says STARTING until the backend is ready (start-up tasks finished)',
      () {
        final c = _read(
          'backend/src/main/java/com/clixsell/pos/common/HealthController.java',
        );
        expect(c, contains('@EventListener(ApplicationReadyEvent.class)'));
        expect(c, contains('Map.of("status", "STARTING")'));
        expect(
          File(
            'backend/src/test/java/com/clixsell/pos/common/HealthControllerTest.java',
          ).existsSync(),
          isTrue,
        );
      },
    );

    test(
      'the store server starts with Windows at once; setup also corrects earlier installations',
      () {
        final tpl = _read('tools/windows_service/ClixSellServer.xml.template');
        expect(tpl, contains('<startmode>Automatic</startmode>'));
        expect(tpl, isNot(contains('<delayedAutoStart')));
        final common = _read(
          'tools/windows_service/ClixSellService.Common.ps1',
        );
        expect(
          common,
          contains("if (\$s.SelectSingleNode('delayedAutoStart'))"),
        );
        final helper = _read('tools/windows_installer/ClixSellSetupHelper.ps1');
        expect(helper, contains(r'& sc.exe config $ServiceId start= auto'));
        expect(helper, contains('-Name DelayedAutostart -Value 0 -Type DWord'));
        expect(
          helper,
          contains('the store server could not be set to start with Windows'),
        );
        final e2e = _read(
          'tools/windows_autoupdate_e2e/Test-AutoUpdateE2E.ps1',
        );
        expect(e2e, contains("'Start=2 DelayedAutostart=0'"));
        expect(
          e2e,
          contains(
            'setup removed the delayed start of the earlier installation',
          ),
        );
        expect(e2e, contains('start= delayed-auto'));
      },
    );
  });

  group('FIX-1 Microsoft C++ runtime (guards of the release tooling)', () {
    final native = _read('tools/windows_release/NativeDependencies.ps1');

    test(
      'the runtime DLLs the owner saw missing are never treated as part of Windows',
      () {
        expect(native, contains('msvcp140'));
        expect(native, contains('vcruntime140(_1|_threads)?'));
        final inbox = RegExp(
          r'\$script:WindowsInboxDlls = @\(([\s\S]*?)\n\)',
        ).firstMatch(native)!.group(1)!.toLowerCase();
        for (final dll in [
          'msvcp140',
          'vcruntime140',
          'concrt140',
          'vccorlib140',
        ]) {
          expect(inbox, isNot(contains(dll)), reason: dll);
        }
        expect(
          inbox,
          contains("'ucrtbase.dll'"),
        ); // the Universal CRT IS part of Windows 10/11
      },
    );

    test(
      'the build copies the official, Microsoft-signed runtime next to the app and stops on any unresolved DLL',
      () {
        final build = _read('tools/windows_release/Build-ClixSellRelease.ps1');
        expect(
          build,
          contains(
            r"$vcRuntime = Copy-VcRuntimeToApp (Join-Path $staging 'app')",
          ),
        );
        expect(
          build,
          contains(
            r'$nativeProblems = Test-NativeDependencies $staging $nativeReport',
          ),
        );
        expect(
          build,
          contains(
            "Stop-Build \"A program in the release needs a DLL that a clean Windows does not have",
          ),
        );
        expect(build, contains('Microsoft Visual C++ Redistributable files'));
        expect(
          build,
          contains("vcRuntime = [ordered]@{ deployment = 'app-local'"),
        );
        expect(native, contains(r"VC\Redist\MSVC\$version\x64"));
        expect(native, contains("O=Microsoft Corporation"));
        expect(native, contains('Nothing was copied from it.'));
        final common = _read(
          'tools/windows_release/ClixSellRelease.Common.ps1',
        );
        expect(
          common,
          contains(r'foreach ($n in (Test-NativeDependencies $Root))'),
        );
        expect(
          common,
          contains(r'foreach ($n in (Test-VcRuntimeSignatures $Root))'),
        );
        // the installer copies the whole app folder (and with it the runtime) in every mode
        final iss = _read('tools/windows_installer/ClixSell.iss');
        expect(
          iss,
          contains(
            r'Source: "{#ReleaseDir}\app\*"; DestDir: "{app}\versions\{#VerDir}\app"; Flags: recursesubdirs createallsubdirs onlyifdoesntexist',
          ),
        );
      },
    );

    test(
      'CI: the native tests run on real Windows, and a job starts the app with the system runtime taken away',
      () {
        final wf = _read('.github/workflows/windows-installer.yml');
        expect(
          wf,
          contains(r'tools\windows_release\Test-NativeDependencies.ps1'),
        );
        final job = wf.substring(wf.indexOf('  clean-runtime:'));
        expect(job, contains('needs: windows-installer'));
        expect(
          job,
          contains(r'tools\windows_clean_runtime\Test-CleanRuntimeLaunch.ps1'),
        );
        // it uploads only its report (no runtime DLLs, no installer, no GitHub Release)
        final up = job.substring(job.indexOf('upload-artifact'));
        expect(up, contains(r'\clean\E2E-*.txt'));
        expect(up, isNot(contains('.dll')));
        expect(up, isNot(contains('.exe')));
        expect(job, isNot(contains('action-gh-release')));
        final t = _read(
          'tools/windows_clean_runtime/Test-CleanRuntimeLaunch.ps1',
        );
        expect(t, contains(r'$StatusDllNotFound = -1073741515'));
        expect(
          t,
          contains(
            r'Must (-not $neg.Running -and $neg.ExitCode -eq $StatusDllNotFound)',
          ),
        );
        expect(t, contains(r'Must $pos.Running'));
        expect(t, contains('the GitHub runner HAS the Microsoft C++ runtime'));
        expect(t, contains('refusing to run'));
      },
    );
  });
}
