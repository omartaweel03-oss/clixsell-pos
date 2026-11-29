import 'package:clixsell_pos/models/sale.dart';
import 'package:clixsell_pos/screens/pos/pos_dialogs.dart';
import 'package:clixsell_pos/services/url_opener.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// M5.2 (A6): "Print receipt" opens the customer's receipt page (?print=1); when that cannot be opened here,
/// the link is shown to open it elsewhere. Only pages under /r/ of the API's own server are opened.
Sale _sale() => Sale.fromJson({
  'saleId': 7,
  'invoiceNumber': 'INV-000007',
  'status': 'COMPLETED',
  'items': <dynamic>[],
  'subtotal': 10,
  'discount': 0,
  'taxRate': 0,
  'tax': 0,
  'total': 10,
  'paymentMethod': 'CARD',
  'receiptCode': 'CLIXSELL-0011223344556677',
  'createdAt': '2026-11-29T10:00:00',
  'completedAt': '2026-11-29T10:00:00',
});

Future<void> _show(
  WidgetTester tester, {
  Future<String> Function()? url,
  Future<bool> Function(String)? open,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ReceiptDialog(sale: _sale(), receiptUrl: url, open: open),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('print opens the receipt page with ?print=1', (tester) async {
    final opened = <String>[];
    await _show(
      tester,
      url: () async => 'http://localhost:8080/r/7.abc',
      open: (u) async {
        opened.add(u);
        return true;
      },
    );
    await tester.tap(find.byKey(const Key('receiptPrintButton')));
    await tester.pumpAndSettle();
    expect(opened, ['http://localhost:8080/r/7.abc?print=1']);
    expect(find.byKey(const Key('receiptLink')), findsNothing);
  });

  testWidgets('not opened here: the link is shown to copy', (tester) async {
    await _show(
      tester,
      url: () async => 'http://localhost:8080/r/7.abc',
      open: (_) async => false,
    );
    await tester.tap(find.byKey(const Key('receiptPrintButton')));
    await tester.pumpAndSettle();
    expect(find.text('http://localhost:8080/r/7.abc'), findsOneWidget);
  });

  testWidgets('server unavailable: a plain message, nothing opened', (
    tester,
  ) async {
    await _show(
      tester,
      url: () async => throw Exception('down'),
      open: (_) async => fail('must not open'),
    );
    await tester.tap(find.byKey(const Key('receiptPrintButton')));
    await tester.pumpAndSettle();
    expect(
      find.text('The receipt page is not available right now. Try again.'),
      findsOneWidget,
    );
  });

  testWidgets('without a link source there is no print button', (tester) async {
    await _show(tester);
    expect(find.byKey(const Key('receiptPrintButton')), findsNothing);
  });

  test('only /r/ pages of the API server are opened', () async {
    const api = 'http://localhost:8080/api';
    for (final bad in [
      'https://localhost:8080/r/7.abc',
      'http://evil.example:8080/r/7.abc',
      'http://localhost:9999/r/7.abc',
      'http://localhost:8080/api/sales',
      'javascript:alert(1)',
      'file:///etc/passwd',
    ]) {
      expect(await openReceiptPage(bad, apiBaseUrl: api), isFalse, reason: bad);
    }
  });
}
