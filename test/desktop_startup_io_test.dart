@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:clixsell_pos/desktop/desktop_config.dart';
import 'package:clixsell_pos/desktop/desktop_startup_io.dart';
import 'package:clixsell_pos/desktop/server_launcher.dart';
import 'package:flutter_test/flutter_test.dart';

/// P-A1 on a real operating system (this test machine): the configuration file is found and read,
/// the health check talks HTTP, and a server process is really started detached — once — and found
/// again instead of being started twice. The "server" here is a tiny Java stand-in that answers
/// /api/health (the real clixsell-backend.jar is started exactly the same way: `java -jar …`).
void main() {
  test('where the settings file is looked for, in order', () {
    expect(
      configCandidates(
        args: const [],
        environment: const {'ProgramData': r'C:\ProgramData'},
        executable: r'C:\Program Files\ClixSell\ClixSellPOS.exe',
        windows: true,
      ),
      [
        r'C:\Program Files\ClixSell\clixsell-client.json',
        r'C:\ProgramData\ClixSell\config\clixsell-client.json',
      ],
    );
    // an explicit file wins and is the only one used
    expect(
      configCandidates(
        args: const ['--config=D:\\test\\cashier.json'],
        environment: const {'CLIXSELL_CLIENT_CONFIG': r'E:\x.json'},
        executable: r'C:\App\ClixSellPOS.exe',
        windows: true,
      ),
      [r'D:\test\cashier.json'],
    );
    expect(
      configCandidates(
        args: const [],
        environment: const {'CLIXSELL_CLIENT_CONFIG': r'E:\x.json'},
        executable: r'C:\App\ClixSellPOS.exe',
        windows: true,
      ),
      [r'E:\x.json'],
    );
    expect(
      configCandidates(
        args: const [],
        environment: const {},
        executable: '/opt/clixsell/clixsell_pos',
        windows: false,
      ),
      ['/opt/clixsell/clixsell-client.json'],
    );
  });

  test('health check over real HTTP: only {"status":"UP"} counts', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var answer = (200, '{"status":"UP"}');
    var slow = false;
    server.listen((request) async {
      if (slow) await Future<void>.delayed(const Duration(seconds: 2));
      request.response
        ..statusCode = request.uri.path == '/api/health' ? answer.$1 : 404
        ..write(answer.$2);
      await request.response.close();
    });
    final probe = healthProbe(
      'http://127.0.0.1:${server.port}/api',
      timeout: const Duration(milliseconds: 500),
    );
    expect(await probe(), isTrue);
    answer = (503, '{"status":"DOWN"}');
    expect(await probe(), isFalse);
    answer = (200, '<html>another program on this port</html>');
    expect(await probe(), isFalse);
    answer = (200, '{"status":"UP"}');
    slow = true;
    expect(await probe(), isFalse); // too slow = not usable
    await server.close(force: true);
    expect(await probe(), isFalse); // nothing listening
  });

  test(
    'settings file given with --config: read; a broken one is reported',
    () async {
      final dir = await Directory.systemTemp.createTemp('clixsell_pa1_cfg');
      addTearDown(() => dir.delete(recursive: true));
      final good = File('${dir.path}/clixsell-client.json')
        ..writeAsStringSync(
          '{"mode":"cashier","serverUrl":"http://192.168.1.20:8080"}',
        );
      final s = (await loadDesktopStartup([
        '--config=${good.path}',
      ], defaultServerUrl: 'http://localhost:8080/api'))!;
      expect(s.error, isNull);
      expect(s.config!.mode, DesktopMode.cashier);
      expect(s.config!.serverUrl, 'http://192.168.1.20:8080/api');
      expect(s.config!.source, good.path);

      final bad = File('${dir.path}/broken.json')
        ..writeAsStringSync('{"mode": ');
      final b = (await loadDesktopStartup([
        '--config=${bad.path}',
      ], defaultServerUrl: 'http://localhost:8080/api'))!;
      expect(b.error, contains('not valid JSON'));
      expect(b.launcher, isNull);
      expect(b.configPaths, [bad.path]);

      // a --config file that does not exist: defaults (this computer, never started)
      final none = (await loadDesktopStartup([
        '--config=${dir.path}/none.json',
      ], defaultServerUrl: 'http://localhost:9/api'))!;
      expect(none.config!.serverUrl, 'http://localhost:9/api');
      expect(none.config!.canStartServer, isFalse);
    },
  );

  test(
    'real detached server process: started once with the right database/port/log, found again, no duplicate',
    () async {
      final javac = await Process.run('which', ['javac']);
      final javaPath = (await Process.run('which', [
        'java',
      ])).stdout.toString().trim();
      if (javac.exitCode != 0 || javaPath.isEmpty) {
        markTestSkipped('needs a JDK (javac/jar)');
        return;
      }
      final dir = await Directory.systemTemp.createTemp('clixsell_pa1_proc');
      final data = Directory('${dir.path}/data')..createSync();
      Directory('${dir.path}/server').createSync();
      File('${dir.path}/FakeServer.java').writeAsStringSync(r'''
import com.sun.net.httpserver.HttpServer;
import java.net.InetSocketAddress;
import java.nio.file.*;
public class FakeServer {
  public static void main(String[] args) throws Exception {
    int port = 0;
    for (String a : args) if (a.startsWith("--server.port=")) port = Integer.parseInt(a.substring(14));
    String report = "args=" + String.join(" ", args) + "\n"
        + "db=" + System.getenv("CLIXSELL_DB_PATH") + "\n"
        + "admin=" + System.getenv("CLIXSELL_ADMIN_PASSWORD") + "\n"
        + "create=" + System.getenv("CLIXSELL_DB_CREATE") + "\n"
        + "cwd=" + Paths.get("").toAbsolutePath() + "\n";
    Files.writeString(Paths.get(System.getenv("CLIXSELL_DB_PATH") + ".report"), report,
        StandardOpenOption.CREATE, StandardOpenOption.APPEND);
    Thread.sleep(1500); // like a real server: not answering at once
    HttpServer s = HttpServer.create(new InetSocketAddress("127.0.0.1", port), 0);
    s.createContext("/api/health", x -> { byte[] b = "{\"status\":\"UP\"}".getBytes();
      x.sendResponseHeaders(200, b.length); x.getResponseBody().write(b); x.close(); });
    s.start();
  }
}
''');
      Process.runSync('javac', ['-d', dir.path, '${dir.path}/FakeServer.java']);
      final manifest = File('${dir.path}/manifest.txt')
        ..writeAsStringSync('Main-Class: FakeServer\n');
      final jarResult = Process.runSync('jar', [
        'cfm',
        '${dir.path}/server/clixsell-backend.jar',
        manifest.path,
        '-C',
        dir.path,
        'FakeServer.class',
      ]);
      expect(jarResult.exitCode, 0, reason: '${jarResult.stderr}');

      final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = free.port;
      await free.close();
      final config = File('${dir.path}/clixsell-client.json')
        ..writeAsStringSync(
          jsonEncode({
            'mode': 'store-server',
            'serverUrl': 'http://127.0.0.1:$port/api',
            'server': {
              'autoStart': true,
              'java': javaPath,
              'jar': 'server/clixsell-backend.jar',
              'database': 'data/test-store.db',
              'logFile': 'data/server.log',
              'arguments': ['--spring.profiles.active=demo'],
            },
          }),
        );

      int? pid;
      addTearDown(() async {
        if (pid != null) Process.killPid(pid);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await dir.delete(recursive: true);
      });

      final first = (await loadDesktopStartup([
        '--config=${config.path}',
      ], defaultServerUrl: 'x'))!;
      expect(first.error, isNull);
      final phases = <LaunchPhase>[];
      final started = await first.launcher!.connect(onPhase: phases.add);
      pid = started.processId;
      expect(started.outcome, LaunchOutcome.startedByApp);
      expect(phases, [LaunchPhase.checking, LaunchPhase.starting]);
      expect(pid, isNotNull);

      final report = File(
        '${data.path}/test-store.db.report',
      ).readAsStringSync();
      expect(report, contains('db=${data.path}/test-store.db'));
      expect(report, contains('--server.port=$port'));
      expect(report, contains('--logging.file.name=${data.path}/server.log'));
      expect(report, contains('--spring.profiles.active=demo'));
      expect(report, contains('admin=null')); // removed, not passed on
      expect(report, contains('create=null'));
      expect(report, contains('cwd=${dir.path}/server'));

      // a second app (or a restart of this one) finds the running server: nothing new is started
      final second = (await loadDesktopStartup([
        '--config=${config.path}',
      ], defaultServerUrl: 'x'))!;
      expect(
        (await second.launcher!.connect()).outcome,
        LaunchOutcome.alreadyRunning,
      );
      expect('\n'.allMatches(report).length, 5); // one start only
      expect(
        File('${data.path}/test-store.db.report').readAsStringSync(),
        report,
      );

      // closing "the app" does not stop the server (other cashiers use it): it still answers
      expect(await healthProbe('http://127.0.0.1:$port/api')(), isTrue);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
