import 'desktop_startup_types.dart';

/// Web: no desktop start-up (the browser app uses the address it was built with).
Future<DesktopStartup?> loadDesktopStartup(
  List<String> args, {
  required String defaultServerUrl,
}) async => null;
