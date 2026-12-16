import 'package:clixsell_pos/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_product_backend.dart';

/// Settings → Software updates: the app shows ONLY the state the store server really reports (the updater's own
/// report, the running release, the installation record). No report = "no report"; the progress bar comes only from
/// real byte counts; "Check for updates" and "Postpone" are requests, never a way around a safety check.
FakeProductBackend _backend() => FakeProductBackend()
  ..seed(name: 'Milk', barcode: '11111111', price: 10, quantity: 20, minStock: 2);

Future<void> _open(
  WidgetTester tester,
  FakeProductBackend backend, {
  String user = 'shini.admin',
  String password = 'Admin-Pass-1',
  Locale? locale,
  bool settle = true,
}) async {
  tester.view.physicalSize = const Size(1440, 1600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ClixSellApp(http: backend.newHttp(), initialLocale: locale));
  await tester.pumpAndSettle();
  await tester.enterText(find.byKey(const Key('loginUsername')), user);
  await tester.enterText(find.byKey(const Key('loginPassword')), password);
  await tester.tap(find.byKey(const Key('loginButton')));
  await tester.pumpAndSettle();
  await tester.ensureVisible(find.byKey(const Key('nav-settings')));
  await tester.tap(find.byKey(const Key('nav-settings')));
  await _settle(tester, settle);
  await tester.ensureVisible(find.byKey(const Key('updateStatusPanel')));
  await _settle(tester, settle);
}

/// An indeterminate progress bar animates for ever: those screens are pumped for a fixed time instead.
Future<void> _settle(WidgetTester tester, bool settle) async {
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }
}

Future<void> _refresh(WidgetTester tester, {bool settle = true}) async {
  await tester.ensureVisible(find.byKey(const Key('updateStatusRefresh')));
  await tester.tap(find.byKey(const Key('updateStatusRefresh')));
  await _settle(tester, settle);
}

Map<String, dynamic> _report(String state, [Map<String, dynamic> extra = const {}]) => {
  'state': state,
  'environment': 'test',
  'enabled': true,
  'ageSeconds': 3,
  'live': true,
  'receivedAt': '2026-12-16T10:00:00Z',
  ...extra,
};

void main() {
  testWidgets('installed version comes from the running release; no updater report is shown as such, never invented', (tester) async {
    final b = _backend();
    await _open(tester, b);
    expect(find.byKey(const Key('updateState-noReport')), findsOneWidget);
    expect(find.text('No report from the updater'), findsOneWidget);
    expect(find.text('ClixSell 1.0.1 (build 2) · abcdef1'), findsOneWidget);
    expect(find.text('Database schema V10'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('a real download report draws the bar from the bytes actually downloaded', (tester) async {
    final b = _backend();
    b.updateStatus['updater'] = _report('DOWNLOADING', {
      'fromVersionDir': '1.0.0-03d38cc',
      'toVersion': '1.0.2',
      'toBuild': 3,
      'toVersionDir': '1.0.2-1234567',
      'downloadedBytes': 5 * 1024 * 1024,
      'totalBytes': 20 * 1024 * 1024,
      'detail': 'downloading ClixSell-1.0.2-1234567.zip',
    });
    await _open(tester, b);
    expect(find.byKey(const Key('updateState-downloading')), findsOneWidget);
    final bar = tester.widget<LinearProgressIndicator>(find.byKey(const Key('updateDownloadProgress')));
    expect(bar.value, 0.25);
    expect(find.text('5.0 MB of 20.0 MB (25%)'), findsOneWidget);
    expect(find.text('1.0.0-03d38cc → 1.0.2-1234567 (build 3)'), findsOneWidget);
    expect(find.text('TEST channel'), findsOneWidget);
  });

  testWidgets('installing without byte counts: an indeterminate bar, no invented percentage', (tester) async {
    final b = _backend();
    b.updateStatus['updater'] = _report('INSTALLING', {'detail': 'BACKED_UP'});
    await _open(tester, b, settle: false);
    expect(find.byKey(const Key('updateState-installing')), findsOneWidget);
    final bar = tester.widget<LinearProgressIndicator>(find.byKey(const Key('updateBusyProgress')));
    expect(bar.value, isNull);
    expect(find.descendant(of: find.byKey(const Key('updateStatusPanel')), matching: find.textContaining('%')), findsNothing);
    // the server stops while the new version is switched in: shown as "restarting", not as a failure
    b.updateStatusDown = true;
    await _refresh(tester, settle: false);
    expect(find.byKey(const Key('updateState-restarting')), findsOneWidget);
    b.updateStatusDown = false;
    b.updateStatus['updater'] = _report('INSTALLED', {'fromVersionDir': '1.0.1-abcdef1', 'toVersionDir': '1.0.2-1234567', 'toBuild': 3});
    await _refresh(tester, settle: false);
    expect(find.byKey(const Key('updateState-installed')), findsOneWidget);
    expect(find.text('Update installed'), findsOneWidget);
  });

  testWidgets('the production installation without a key says updates are off, and why', (tester) async {
    final b = _backend();
    b.updateStatus['updater'] = _report('DISABLED', {'environment': 'production', 'enabled': false});
    await _open(tester, b);
    expect(find.text('Automatic updates off'), findsOneWidget);
    expect(find.textContaining('accepts only updates signed by an approved key'), findsOneWidget);
    expect(find.text('Production channel'), findsOneWidget);
  });

  testWidgets('rolled back, refused and stale reports are shown honestly', (tester) async {
    final b = _backend();
    b.updateStatus['updater'] = _report('ROLLED_BACK');
    await _open(tester, b);
    expect(find.text('Update failed, previous version restored'), findsOneWidget);
    b.updateStatus['updater'] = _report('REJECTED', {'detail': 'DOWNGRADE: build 1 is not newer than the installed 2'});
    await _refresh(tester);
    expect(find.text('Update refused (security check)'), findsOneWidget);
    expect(find.textContaining('DOWNGRADE'), findsOneWidget);
    b.updateStatus['updater'] = _report('UP_TO_DATE', {'live': false, 'ageSeconds': 600});
    await _refresh(tester);
    expect(find.byKey(const Key('updateNotLive')), findsOneWidget);
  });

  testWidgets('last automatic update from the installation record', (tester) async {
    final b = _backend();
    b.updateStatus['installation'] = {
      'mode': 'server',
      'previousVersionDir': '1.0.0-03d38cc',
      'updatedAt': '2026-12-16T10:05:00Z',
      'updatedBy': 'clixsell-updater',
      'serverHold': false,
    };
    b.updateStatus['updater'] = _report('UP_TO_DATE');
    await _open(tester, b);
    expect(find.byKey(const Key('updateLastUpdate')), findsOneWidget);
    expect(find.textContaining('Last update: from 1.0.0-03d38cc'), findsOneWidget);
    expect(find.textContaining('(automatic)'), findsOneWidget);
  });

  testWidgets('check now and postpone are requests to the server; postpone shows resume', (tester) async {
    final b = _backend();
    b.updateStatus['updater'] = _report('UP_TO_DATE');
    await _open(tester, b);
    await tester.ensureVisible(find.byKey(const Key('updateCheckNow')));
    await tester.tap(find.byKey(const Key('updateCheckNow')));
    await tester.pumpAndSettle();
    expect(b.updateRequests, ['check']);
    expect(find.textContaining('Check requested'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('updatePostpone')));
    await tester.tap(find.byKey(const Key('updatePostpone')));
    await tester.pumpAndSettle();
    expect(b.updateRequests, ['check', 'postpone:24']);
    expect(find.byKey(const Key('updatePostponed')), findsOneWidget);
    expect(find.textContaining('shini.admin'), findsWidgets);
    await tester.ensureVisible(find.byKey(const Key('updateResume')));
    await tester.tap(find.byKey(const Key('updateResume')));
    await tester.pumpAndSettle();
    expect(b.updateRequests.last, 'resume');
    expect(find.byKey(const Key('updatePostpone')), findsOneWidget);
  });

  testWidgets('System Admin sees the panel too', (tester) async {
    final b = _backend();
    await _open(tester, b, user: 'sysadmin', password: 'Admin-Pass-1');
    expect(find.byKey(const Key('updateStatusPanel')), findsOneWidget);
  });

  testWidgets('Arabic', (tester) async {
    final b = _backend();
    b.updateStatus['updater'] = _report('WAITING_FOR_SAFE_TIME', {'nextCheckAt': '2026-12-16T10:30:00Z'});
    await _open(tester, b, locale: const Locale('ar'));
    expect(find.text('تحديثات البرنامج'), findsOneWidget);
    expect(find.text('بانتظار وقت آمن'), findsOneWidget);
    expect(find.textContaining('لا يُقاطَع البيع أبداً'), findsOneWidget);
    expect(find.text('البحث عن تحديثات'), findsOneWidget);
    expect(find.text('ClixSell 1.0.1 (البناء 2) · abcdef1'), findsOneWidget);
  });
}
