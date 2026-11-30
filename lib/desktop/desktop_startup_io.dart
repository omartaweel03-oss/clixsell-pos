import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'desktop_config.dart';
import 'desktop_startup_types.dart';
import 'server_launcher.dart';

/// Name of the desktop app's configuration file.
const configFileName = 'clixsell-client.json';

/// Native desktop (Windows; also macOS / Linux developer builds): finds the configuration, in order
///   1. `--config=<file>` on the command line,
///   2. the `CLIXSELL_CLIENT_CONFIG` environment variable,
///   3. `clixsell-client.json` next to the program (a portable test package),
///   4. Windows: `%ProgramData%\ClixSell\config\clixsell-client.json` (the future installer's place).
/// Without any file: the server on this computer at [defaultServerUrl], never started by the app.
/// Phones and tablets (Android branch) return null: nothing changes there.
Future<DesktopStartup?> loadDesktopStartup(
  List<String> args, {
  required String defaultServerUrl,
}) async {
  if (!(Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
    return null;
  }
  final windows = Platform.isWindows;
  final candidates = configCandidates(
    args: args,
    environment: Platform.environment,
    executable: Platform.resolvedExecutable,
    windows: windows,
  );
  DesktopConfig? config;
  try {
    for (final path in candidates) {
      final file = File(path);
      if (!file.existsSync()) continue;
      config = DesktopConfig.parse(
        await file.readAsString(),
        directory: file.parent.path,
        windows: windows,
        source: file.path,
      );
      break;
    }
    config ??= DesktopConfig.defaults(defaultServerUrl);
  } on DesktopConfigException catch (e) {
    return DesktopStartup(configPaths: candidates, error: e.message);
  } on FileSystemException catch (e) {
    return DesktopStartup(
      configPaths: candidates,
      error: 'The configuration file cannot be read (${e.message}).',
    );
  }
  return DesktopStartup(
    configPaths: candidates,
    config: config,
    launcher: ServerLauncher(
      config: config,
      probe: healthProbe(config.serverUrl),
      startProcess: startDetached,
      fileExists: (p) => File(p).existsSync(),
      directoryExists: (p) => Directory(p).existsSync(),
      parentEnvironment: Platform.environment,
    ),
  );
}

/// The places [loadDesktopStartup] looks for the configuration, in order (an explicit
/// `--config=` / `CLIXSELL_CLIENT_CONFIG` comes first and is the only one used when given).
List<String> configCandidates({
  required List<String> args,
  required Map<String, String> environment,
  required String executable,
  required bool windows,
}) {
  for (final a in args) {
    if (a.startsWith('--config=') && a.length > '--config='.length) {
      return [a.substring('--config='.length)];
    }
  }
  final fromEnv = environment['CLIXSELL_CLIENT_CONFIG'];
  if (fromEnv != null && fromEnv.trim().isNotEmpty) return [fromEnv.trim()];
  final sep = windows ? r'\' : '/';
  final exeDir = executable.substring(
    0,
    executable.lastIndexOf(windows ? RegExp(r'[\\/]') : RegExp('/')) + 1,
  );
  return [
    '$exeDir$configFileName',
    if (windows)
      '${environment['ProgramData'] ?? environment['PROGRAMDATA'] ?? r'C:\ProgramData'}${sep}ClixSell${sep}config$sep$configFileName',
  ];
}

/// `GET <serverUrl>/health` must answer `{"status":"UP"}` within [timeout].
ServerProbe healthProbe(
  String serverUrl, {
  http.Client? client,
  Duration timeout = const Duration(seconds: 3),
}) {
  final c = client ?? http.Client();
  final uri = Uri.parse('$serverUrl/health');
  return () async {
    try {
      final response = await c.get(uri).timeout(timeout);
      return response.statusCode == 200 &&
          RegExp(r'"status"\s*:\s*"UP"').hasMatch(response.body);
    } catch (_) {
      return false;
    }
  };
}

/// Starts the server detached from the app (no console window with `javaw.exe`; keeps running when
/// the app closes, because other cashiers may be using it). Returns its process id.
Future<int?> startDetached({
  required String executable,
  required List<String> arguments,
  required Map<String, String> environment,
  required String workingDirectory,
}) async {
  final process = await Process.start(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    environment: environment,
    includeParentEnvironment: false,
    mode: ProcessStartMode.detached,
  );
  return process.pid;
}
