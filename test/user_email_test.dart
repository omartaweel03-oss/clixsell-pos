import 'package:clixsell_pos/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_product_backend.dart';

/// V9 (M5.4): an optional e-mail per account; sign in with the username or
/// the e-mail.
Future<void> _start(
  WidgetTester tester,
  FakeProductBackend backend, {
  Locale? locale,
}) async {
  tester.view.physicalSize = const Size(1440, 1000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ClixSellApp(http: backend.newHttp(), initialLocale: locale),
  );
  await tester.pumpAndSettle();
}

Future<void> _signIn(WidgetTester tester, String user, String password) async {
  await tester.enterText(find.byKey(const Key('loginUsername')), user);
  await tester.enterText(find.byKey(const Key('loginPassword')), password);
  await tester.tap(find.byKey(const Key('loginButton')));
  await tester.pumpAndSettle();
}

Future<void> _newCashier(
  WidgetTester tester,
  String username,
  String email,
) async {
  await tester.tap(find.byKey(const Key('addAccountButton')));
  await tester.pumpAndSettle();
  await tester.enterText(find.byKey(const Key('accountFullName')), 'Lina S');
  await tester.enterText(find.byKey(const Key('accountUsername')), username);
  await tester.enterText(find.byKey(const Key('accountEmail')), email);
  await tester.enterText(
    find.byKey(const Key('accountPassword')),
    'Lina-Till-Pass-7',
  );
  await tester.tap(find.byKey(const Key('accountSaveButton')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('login field says "Username or email" (EN and AR)', (
    tester,
  ) async {
    await _start(tester, FakeProductBackend());
    expect(find.text('Username or email'), findsOneWidget);
  });

  testWidgets('Arabic login field', (tester) async {
    await _start(tester, FakeProductBackend(), locale: const Locale('ar'));
    expect(find.text('اسم المستخدم أو البريد الإلكتروني'), findsOneWidget);
  });

  testWidgets(
    'Store Admin adds a cashier with an e-mail; it is shown; the cashier signs in with it',
    (tester) async {
      final b = FakeProductBackend();
      await _start(tester, b);
      await _signIn(tester, 'shini.admin', 'Admin-Pass-1');
      await tester.ensureVisible(find.byKey(const Key('nav-cashiers')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('nav-cashiers')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('nav-cashiers')));
      await tester.pumpAndSettle();
      // invalid address: refused in the form, nothing sent
      await _newCashier(tester, 'shini.lina', 'not-an-address');
      expect(
        find.text('Enter a valid email address, or leave it empty'),
        findsOneWidget,
      );
      expect(b.userByName('shini.lina'), isNull);
      await tester.enterText(
        find.byKey(const Key('accountEmail')),
        ' Lina@Example.com ',
      );
      await tester.tap(find.byKey(const Key('accountSaveButton')));
      await tester.pumpAndSettle();
      final lina = b.userByName('shini.lina')!;
      expect(lina['email'], 'lina@example.com');
      expect(find.byKey(Key('userEmail-${lina['userId']}')), findsOneWidget);
      // the same address again: the server's answer is shown on the field
      await _newCashier(tester, 'shini.lina2', 'lina@example.com');
      expect(
        find.text('This email address is already used by another account'),
        findsOneWidget,
      );
      expect(b.userByName('shini.lina2'), isNull);
      await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('accountEmail')), findsNothing);
      // let the "created" message expire: it covers the bottom of the sidebar
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('logoutButton')));
      await tester.tap(find.byKey(const Key('logoutButton')));
      await tester.pumpAndSettle();
      await _signIn(tester, 'LINA@example.com', 'Lina-Till-Pass-7');
      expect(find.byKey(const Key('loginButton')), findsNothing);
      expect(find.textContaining('Lina S'), findsWidgets);
    },
  );

  testWidgets('a cashier without e-mail is created as before', (tester) async {
    final b = FakeProductBackend();
    await _start(tester, b);
    await _signIn(tester, 'shini.admin', 'Admin-Pass-1');
    await tester.ensureVisible(find.byKey(const Key('nav-cashiers')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('nav-cashiers')));
    await tester.pumpAndSettle();
    await _newCashier(tester, 'shini.omar', '');
    expect(b.userByName('shini.omar')!['email'], isNull);
    expect(b.requests.last, 'POST /api/store/cashiers');
  });
}
