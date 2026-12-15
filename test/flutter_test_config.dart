import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Runs before every test file: an empty, in-memory browser storage before EVERY test — the saved
/// language (Settings → Language) and, since Offline & Sync M1, the unfinished POS invoice — so no
/// test depends on another (each test starts like a fresh browser).
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  SharedPreferences.setMockInitialValues({});
  setUp(() => SharedPreferences.setMockInitialValues({}));
  await testMain();
}
