import 'dart:convert';

/// How this computer uses ClixSell (Windows desktop app, P-A1).
///
/// * [storeServer] — Mode A, the store's main computer: the local Spring Boot server and the store
///   database live here. The app connects to `localhost` and may start the server itself if it is
///   not running yet (only when the configuration says so).
/// * [cashier] — Mode B, a cashier computer: only the app runs here. It connects to the main computer
///   over the store network and never starts a server.
enum DesktopMode { storeServer, cashier }

/// The settings of the desktop app, read from `clixsell-client.json`.
///
/// Example (store's main computer, starting the bundled server when needed):
/// ```json
/// {
///   "mode": "store-server",
///   "serverUrl": "http://localhost:8080/api",
///   "server": {
///     "autoStart": true,
///     "java": "runtime/bin/javaw.exe",
///     "jar": "server/clixsell-backend.jar",
///     "database": "C:/ProgramData/ClixSell/data/clixsell.db",
///     "logFile": "C:/ProgramData/ClixSell/logs/server.log",
///     "arguments": []
///   }
/// }
/// ```
/// Example (cashier computer): `{"mode": "cashier", "serverUrl": "http://192.168.1.20:8080/api"}`.
///
/// Relative paths are relative to the folder of the configuration file. The file holds no passwords
/// or keys: the server's secrets stay in its own data folder.
class DesktopConfig {
  const DesktopConfig({
    required this.mode,
    required this.serverUrl,
    this.server,
    this.source,
  });

  final DesktopMode mode;

  /// Base address of the ClixSell API, e.g. `http://localhost:8080/api`.
  final String serverUrl;

  /// How to start the local server (store's main computer only); null = never start one.
  final LocalServerSettings? server;

  /// The file these settings came from (null = built-in defaults). Shown when something fails.
  final String? source;

  /// True when the app may start the local server itself.
  bool get canStartServer =>
      mode == DesktopMode.storeServer && server != null && server!.autoStart;

  /// The settings used when there is no configuration file: the server on this computer
  /// ([defaultServerUrl], normally `http://localhost:8080/api`), never started by the app.
  factory DesktopConfig.defaults(String defaultServerUrl) => DesktopConfig(
    mode: DesktopMode.storeServer,
    serverUrl: normalizeServerUrl(defaultServerUrl),
  );

  /// Reads the JSON text of a configuration file located in [directory].
  /// Throws [DesktopConfigException] with a clear reason when something is wrong: a broken
  /// configuration is reported, never silently replaced by defaults.
  factory DesktopConfig.parse(
    String text, {
    required String directory,
    required bool windows,
    String? source,
  }) {
    final Object? json;
    try {
      // a UTF-8 byte order mark (Notepad, PowerShell 5 "Out-File -Encoding utf8") is not an error
      json = jsonDecode(text.startsWith('\uFEFF') ? text.substring(1) : text);
    } on FormatException catch (e) {
      throw DesktopConfigException(
        'The file is not valid JSON (${e.message}).',
      );
    }
    if (json is! Map<String, dynamic>) {
      throw const DesktopConfigException(
        'The file must contain one JSON object.',
      );
    }
    final mode = switch (json['mode'] ?? 'store-server') {
      'store-server' => DesktopMode.storeServer,
      'cashier' => DesktopMode.cashier,
      final other => throw DesktopConfigException(
        '"mode" must be "store-server" or "cashier", not "$other".',
      ),
    };
    final url = json['serverUrl'];
    if (url is! String || url.trim().isEmpty) {
      throw const DesktopConfigException(
        '"serverUrl" is missing (e.g. "http://localhost:8080/api").',
      );
    }
    final serverUrl = normalizeServerUrl(url);

    LocalServerSettings? server;
    final rawServer = json['server'];
    if (rawServer != null && mode == DesktopMode.storeServer) {
      if (rawServer is! Map<String, dynamic>) {
        throw const DesktopConfigException('"server" must be a JSON object.');
      }
      server = LocalServerSettings._parse(
        rawServer,
        serverUrl: serverUrl,
        directory: directory,
        windows: windows,
      );
    }
    return DesktopConfig(
      mode: mode,
      serverUrl: serverUrl,
      server: server,
      source: source,
    );
  }

  /// `http(s)://host[:port][/path]` without a trailing slash; `/api` is added when no path is given.
  static String normalizeServerUrl(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        !(uri.scheme == 'http' || uri.scheme == 'https') ||
        uri.host.isEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty) {
      throw DesktopConfigException(
        '"serverUrl" must be an address like http://192.168.1.20:8080/api, not "$value".',
      );
    }
    var path = uri.path;
    while (path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    if (path.isEmpty) path = '/api';
    return uri.replace(path: path).toString();
  }
}

/// How the app starts the local server on the store's main computer (Mode A).
class LocalServerSettings {
  const LocalServerSettings({
    required this.autoStart,
    required this.java,
    required this.jar,
    required this.database,
    required this.port,
    this.logFile,
    this.arguments = const [],
    this.environment = const {},
    this.workingDirectory,
  });

  final bool autoStart;

  /// Java runtime to use, normally the bundled one (`runtime/bin/javaw.exe`: no console window).
  final String java;

  /// The ClixSell server (`clixsell-backend.jar`).
  final String jar;

  /// The store database file (`CLIXSELL_DB_PATH`). Always an absolute path, set explicitly:
  /// the app never guesses where store data lives.
  final String database;

  /// Port of [DesktopConfig.serverUrl]; the server is started on it.
  final int port;

  /// Where the server writes its log (`--logging.file.name`); null = no log file.
  final String? logFile;

  /// Extra server arguments, e.g. `--spring.profiles.active=demo` in a test package.
  final List<String> arguments;

  /// Extra environment variables for the server (no secrets: see [_forbiddenEnvironment]).
  final Map<String, String> environment;

  /// Folder the server runs in; null = the folder of [jar].
  final String? workingDirectory;

  /// Never taken from the client configuration: passwords do not belong in a plain JSON file,
  /// and database creation is not something a cashier's double-click may switch on.
  static const _forbiddenEnvironment = {
    'CLIXSELL_ADMIN_PASSWORD',
    'CLIXSELL_DB_CREATE',
    'CLIXSELL_DB_PATH', // use "database"
  };

  static LocalServerSettings _parse(
    Map<String, dynamic> json, {
    required String serverUrl,
    required String directory,
    required bool windows,
  }) {
    final autoStart = json['autoStart'] ?? false;
    if (autoStart is! bool) {
      throw const DesktopConfigException(
        '"server.autoStart" must be true or false.',
      );
    }
    final uri = Uri.parse(serverUrl);
    if (autoStart && !_isThisComputer(uri.host)) {
      throw DesktopConfigException(
        'The app can only start a server on this computer, but "serverUrl" points to '
        '"${uri.host}". Use "localhost", or set "autoStart": false.',
      );
    }
    String path(String key, {required String fallback}) {
      final value = json[key] ?? fallback;
      if (value is! String || value.trim().isEmpty) {
        throw DesktopConfigException('"server.$key" is missing.');
      }
      return resolvePath(value.trim(), directory, windows: windows);
    }

    final database = json['database'];
    if (autoStart && (database is! String || database.trim().isEmpty)) {
      throw const DesktopConfigException(
        '"server.database" is missing: the full path of the store database must be given.',
      );
    }
    final logFile = json['logFile'];
    final workingDirectory = json['workingDirectory'];
    final rawArguments = json['arguments'] ?? const [];
    if (rawArguments is! List || rawArguments.any((a) => a is! String)) {
      throw const DesktopConfigException(
        '"server.arguments" must be a list of texts.',
      );
    }
    final rawEnvironment = json['environment'] ?? const {};
    if (rawEnvironment is! Map ||
        rawEnvironment.values.any((v) => v is! String)) {
      throw const DesktopConfigException(
        '"server.environment" must map names to texts.',
      );
    }
    final environment = <String, String>{
      for (final e in rawEnvironment.entries)
        e.key as String: e.value as String,
    };
    for (final name in environment.keys) {
      if (_forbiddenEnvironment.contains(name.toUpperCase())) {
        throw DesktopConfigException('"server.environment" may not set $name.');
      }
    }
    return LocalServerSettings(
      autoStart: autoStart,
      java: path(
        'java',
        fallback: windows ? 'runtime/bin/javaw.exe' : 'runtime/bin/java',
      ),
      jar: path('jar', fallback: 'server/clixsell-backend.jar'),
      database: database is String && database.trim().isNotEmpty
          ? resolvePath(database.trim(), directory, windows: windows)
          : '',
      port: uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80),
      logFile: logFile is String && logFile.trim().isNotEmpty
          ? resolvePath(logFile.trim(), directory, windows: windows)
          : null,
      arguments: [for (final a in rawArguments) a as String],
      environment: environment,
      workingDirectory:
          workingDirectory is String && workingDirectory.trim().isNotEmpty
          ? resolvePath(workingDirectory.trim(), directory, windows: windows)
          : null,
    );
  }

  static bool _isThisComputer(String host) =>
      host == 'localhost' ||
      host == '127.0.0.1' ||
      host == '::1' ||
      host == '[::1]';

  /// [value] if absolute, else [directory]/[value]; uses `\` on Windows.
  static String resolvePath(
    String value,
    String directory, {
    required bool windows,
  }) {
    final sep = windows ? r'\' : '/';
    String clean(String p) => windows ? p.replaceAll('/', r'\') : p;
    final v = clean(value);
    final absolute = windows
        ? RegExp(r'^[A-Za-z]:\\').hasMatch(v) || v.startsWith(r'\\')
        : v.startsWith('/');
    if (absolute) return v;
    var d = clean(directory);
    while (d.endsWith(sep) && d.length > 1) {
      d = d.substring(0, d.length - 1);
    }
    var rest = v;
    while (rest.startsWith('.$sep')) {
      rest = rest.substring(2);
    }
    return '$d$sep$rest';
  }
}

class DesktopConfigException implements Exception {
  const DesktopConfigException(this.message);

  final String message;

  @override
  String toString() => message;
}
