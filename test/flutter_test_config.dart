import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:clixsell_pos/widgets/app_sidebar.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Runs before every test file: an empty, in-memory browser storage before EVERY test — the saved
/// language (Settings → Language) and, since Offline & Sync M1, the unfinished POS invoice — so no
/// test depends on another (each test starts like a fresh browser).
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  SharedPreferences.setMockInitialValues({});
  setUp(() => SharedPreferences.setMockInitialValues({}));
  // flutter_test reports Android as the platform; the AI camera page (Android
  // only) is off unless a test turns it on, so other tests see the normal
  // desktop pages and never open the real camera plugin.
  debugAiCameraAvailable = false;
  await testMain();
}
