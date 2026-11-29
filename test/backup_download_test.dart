import 'dart:typed_data';

import 'package:clixsell_pos/screens/settings/settings_dialogs.dart';
import 'package:clixsell_pos/services/settings_api_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_product_backend.dart';

/// M5.3: the System Admin downloads a listed backup from Settings → Backup.
void main() {
  testWidgets('download saves exactly that backup file', (tester) async {
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final backend = FakeProductBackend();
    final http = backend.newHttp();
    final login =
        await http.post('/auth/login', {
              'username': 'sysadmin',
              'password': 'Admin-Pass-1',
            })
            as Map<String, dynamic>;
    http.token = login['token'] as String;
    final saved = <String, Uint8List>{};
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BackupDialog(
            api: SettingsApiClient(http),
            save: (name, bytes) async {
              saved[name] = bytes;
              return true;
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('createBackupButton')));
    await tester.pumpAndSettle();
    const name = 'clixsell-backup-20261116-100001.db';
    await tester.tap(find.byKey(const ValueKey('backupDownload-$name')));
    await tester.pumpAndSettle();
    expect(saved.keys, [name]);
    expect(String.fromCharCodes(saved[name]!), 'SQLite format 3 $name');
    expect(backend.requests, contains('GET /api/admin/backups/$name/download'));
    expect(find.text('Backup $name downloaded'), findsOneWidget);
    expect(find.textContaining('restore --database'), findsOneWidget);
  });
}
