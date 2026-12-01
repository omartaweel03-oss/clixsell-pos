import 'desktop_config.dart';
import 'server_launcher.dart';

/// The desktop app's server settings, read once at start.
class DesktopStartup {
  const DesktopStartup({
    required this.configPaths,
    this.config,
    this.error,
    this.launcher,
  });

  /// The configuration in use; null when [error] is set.
  final DesktopConfig? config;

  /// Why the configuration file could not be used (shown on the start screen; nothing is started).
  final String? error;

  /// Gets the server (null when [error] is set).
  final ServerLauncher? launcher;

  /// Where the app looked for `clixsell-client.json`, in order (shown when something is wrong).
  final List<String> configPaths;
}
