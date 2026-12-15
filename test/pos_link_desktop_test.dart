import 'package:clixsell_pos/main.dart';
import 'package:clixsell_pos/models/product.dart';
import 'package:clixsell_pos/models/product_category.dart';
import 'package:clixsell_pos/models/product_package.dart';
import 'package:clixsell_pos/models/sale.dart';
import 'package:clixsell_pos/screens/pos/connect_mobile_dialog.dart';
import 'package:clixsell_pos/screens/pos/pos_page.dart';
import 'package:clixsell_pos/services/api_http.dart';
import 'package:clixsell_pos/services/pos_link_client.dart';
import 'package:clixsell_pos/state/cart_storage.dart';
import 'package:clixsell_pos/state/desktop_pos_link.dart';
import 'package:clixsell_pos/state/pos_cart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_product_backend.dart';

/// Mobile ↔ Desktop POS link, desktop side: the invoice id lifecycle, adding phone items with the
/// POS cart's own rules, duplicate / stale / busy protection, acknowledgements, and the POS screen.

Product _p(String id, {double price = 5, int qty = 10}) => Product(
  id: id,
  name: 'P$id',
  barcode: '1000000$id',
  category: ProductCategory.dairy,
  price: price,
  quantity: qty,
  minStockLevel: 1,
  supplier: 'Co',
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
);

Sale _suspended() => Sale.fromJson({
  'saleId': 7,
  'invoiceNumber': 'INV-000007',
  'status': 'SUSPENDED',
  'cashierName': 'Lina',
  'items': [
    {'saleItemId': 1, 'productId': 1, 'productName': 'P1', 'quantity': 1, 'unitPrice': 5.0,
     'lineTotal': 5.0, 'returnedQuantity': 0, 'returnableQuantity': 1},
  ],
  'subtotal': 5.0, 'discount': 0, 'taxRate': 16, 'tax': 0.8, 'total': 5.8,
  'createdAt': '2026-11-04T10:00:00',
});

class _MemStorage implements CartStorage {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String json) async => value = json;
  @override
  Future<void> clear() async => value = null;
}

/// A fake server for [DesktopPosLink]: items are delivered until acknowledged.
class _FakeLinkApi extends PosLinkClient {
  _FakeLinkApi() : super(ApiHttp(baseUrl: 'http://x/api'));

  String state = 'CONNECTED';
  String? closeReason;
  final List<DeliveredItem> queue = [];
  final List<Map<String, String>> acks = [];
  final List<({String cartId, bool accepting})> polls = [];
  int failAcks = 0;
  ApiException? pollError;
  bool disconnected = false;

  @override
  Future<PairingCode> createPairing() async => const PairingCode(
    pairingId: 'pairing-0000000000000001',
    qrCode: 'CLIXSELL-PAIR:1:pairing-0000000000000001:secret-00000000000001',
    expiresInSeconds: 120,
  );

  @override
  Future<DesktopPollResult> desktopPoll(String pairingId, {required String cartId, required bool accepting}) async {
    final e = pollError;
    if (e != null) throw e;
    polls.add((cartId: cartId, accepting: accepting));
    return DesktopPollResult(
      state: state,
      phoneConnected: state == 'CONNECTED',
      closeReason: closeReason,
      items: state == 'CONNECTED' ? List.of(queue) : const [],
    );
  }

  @override
  Future<void> desktopAck(String pairingId, Map<String, String> outcomes) async {
    if (failAcks > 0) {
      failAcks--;
      throw const ApiException.network('lost');
    }
    acks.add(Map.of(outcomes));
    queue.removeWhere((i) => outcomes.containsKey(i.clientItemId));
  }

  @override
  Future<void> disconnect(String pairingId) async => disconnected = true;
}

DeliveredItem _item(String id, String cartId, {String productId = '1', int q = 1, int? packageId}) =>
    DeliveredItem(clientItemId: id, cartId: cartId, productId: productId, quantity: q, packageId: packageId);

void main() {
  group('invoice id (cart generation)', () {
    test('every new invoice gets a new id; the same invoice keeps it', () {
      final cart = PosCart();
      final first = cart.cartId;
      expect(first, matches(RegExp(r'^[A-Za-z0-9_-]{16,64}$')));
      cart.add(_p('1'));
      expect(cart.cartId, first, reason: 'adding keeps the invoice');
      cart.reset();
      final second = cart.cartId;
      expect(second, isNot(first), reason: 'new invoice / suspended');
      cart.add(_p('1'));
      cart.clearLines();
      expect(cart.cartId, isNot(second), reason: 'a cancelled invoice is not reused');
      final third = cart.cartId;
      cart.add(_p('1'));
      cart.beginCheckout('pos-1', {'x': 1});
      expect(cart.cartId, third, reason: 'checkout in flight: same invoice');
      cart.checkoutCompleted();
      expect(cart.cartId, isNot(third), reason: 'completed');
      final fourth = cart.cartId;
      cart.add(_p('1'));
      cart.beginCheckout('pos-2', {'x': 1});
      cart.checkoutUnanswered();
      cart.discardUncertainCheckout();
      expect(cart.cartId, isNot(fourth), reason: 'discarded uncertain checkout');
    });

    test('resuming a suspended invoice is another invoice', () {
      final cart = PosCart();
      final before = cart.cartId;
      cart.resume(_suspended(), [_p('1')]);
      expect(cart.cartId, isNot(before));
    });

    test('an app restart restores the same invoice with the same id and handled phone items', () async {
      final storage = _MemStorage();
      final cart = PosCart(storage: storage);
      await cart.restoreSaved([_p('1')]);
      cart.applyPhoneItem(clientItemId: 'item-00000000000001', cartId: cart.cartId, product: _p('1'), quantity: 2);
      await cart.persistNow();
      final id = cart.cartId;

      final again = PosCart(storage: storage);
      await again.restoreSaved([_p('1')]);
      expect(again.cartId, id);
      expect(again.lines.single.quantity, 2);
      // the same item delivered again after the restart is not added again
      final o = again.applyPhoneItem(
        clientItemId: 'item-00000000000001',
        cartId: id,
        product: _p('1'),
        quantity: 2,
      );
      expect(o, PhoneItemOutcome.added);
      expect(again.lines.single.quantity, 2);
    });
  });

  group('applyPhoneItem', () {
    test('adds the quantity with the product as loaded (never a phone price)', () {
      final cart = PosCart();
      final o = cart.applyPhoneItem(
        clientItemId: 'item-00000000000001',
        cartId: cart.cartId,
        product: _p('1', price: 7.5),
        quantity: 3,
      );
      expect(o, PhoneItemOutcome.added);
      expect(cart.lines.single.quantity, 3);
      expect(cart.lines.single.product.price, 7.5);
      expect(cart.subtotal, 22.5);
    });

    test('the same client item id is never added twice', () {
      final cart = PosCart();
      for (var i = 0; i < 3; i++) {
        cart.applyPhoneItem(clientItemId: 'item-00000000000001', cartId: cart.cartId, product: _p('1'), quantity: 2);
      }
      expect(cart.lines.single.quantity, 2);
    });

    test('an item for another invoice is refused and nothing changes', () {
      final cart = PosCart();
      final old = cart.cartId;
      cart.reset();
      final o = cart.applyPhoneItem(clientItemId: 'item-00000000000001', cartId: old, product: _p('1'), quantity: 1);
      expect(o, PhoneItemOutcome.staleCart);
      expect(cart.isEmpty, isTrue);
    });

    test('nothing is added during a checkout or while a payment dialog holds the invoice', () {
      final cart = PosCart();
      cart.add(_p('1'));
      final release = cart.holdPhoneItems();
      expect(cart.acceptsPhoneItems, isFalse);
      expect(
        cart.applyPhoneItem(clientItemId: 'item-00000000000001', cartId: cart.cartId, product: _p('2'), quantity: 1),
        PhoneItemOutcome.cartBusy,
      );
      release();
      release(); // twice is harmless
      expect(cart.acceptsPhoneItems, isTrue);
      cart.beginCheckout('pos-1', {'x': 1});
      expect(cart.acceptsPhoneItems, isFalse);
      expect(
        cart.applyPhoneItem(clientItemId: 'item-00000000000002', cartId: cart.cartId, product: _p('2'), quantity: 1),
        PhoneItemOutcome.cartBusy,
      );
      expect(cart.lines, hasLength(1));
    });

    test('stock: all or nothing, counting what is already on the invoice', () {
      final cart = PosCart();
      final milk = _p('1', qty: 5);
      cart.add(milk);
      cart.add(milk);
      expect(
        cart.applyPhoneItem(clientItemId: 'item-00000000000001', cartId: cart.cartId, product: milk, quantity: 4),
        PhoneItemOutcome.stockLimit,
      );
      expect(cart.lines.single.quantity, 2);
      expect(
        cart.applyPhoneItem(clientItemId: 'item-00000000000002', cartId: cart.cartId, product: milk, quantity: 3),
        PhoneItemOutcome.added,
      );
      expect(cart.lines.single.quantity, 5);
      expect(
        cart.applyPhoneItem(
          clientItemId: 'item-00000000000003',
          cartId: cart.cartId,
          product: _p('2', qty: 0),
          quantity: 1,
        ),
        PhoneItemOutcome.outOfStock,
      );
    });

    test('missing product, invalid package and invalid quantities are refused', () {
      final cart = PosCart();
      expect(
        cart.applyPhoneItem(clientItemId: 'item-00000000000001', cartId: cart.cartId, product: null, quantity: 1),
        PhoneItemOutcome.notFound,
      );
      const otherPack = ProductPackage(
        packageId: 9,
        productId: '2',
        name: 'Box',
        unitsPerPackage: 6,
        price: 20,
        active: true,
      );
      expect(
        cart.applyPhoneItem(
          clientItemId: 'item-00000000000002',
          cartId: cart.cartId,
          product: _p('1', qty: 50),
          quantity: 1,
          packageId: 9,
          package: otherPack,
        ),
        PhoneItemOutcome.packageInvalid,
      );
      for (final q in [0, -1, 100]) {
        expect(
          cart.applyPhoneItem(clientItemId: 'item-0000000000000q$q', cartId: cart.cartId, product: _p('1'), quantity: q),
          PhoneItemOutcome.stockLimit,
        );
      }
      expect(cart.isEmpty, isTrue);
    });

    test('a package is added as packages and counted in pieces', () {
      final cart = PosCart();
      const box = ProductPackage(packageId: 3, productId: '1', name: 'Box 6', unitsPerPackage: 6, price: 27, active: true);
      final milk = _p('1', qty: 12);
      expect(
        cart.applyPhoneItem(
          clientItemId: 'item-00000000000001',
          cartId: cart.cartId,
          product: milk,
          quantity: 2,
          packageId: 3,
          package: box,
        ),
        PhoneItemOutcome.added,
      );
      expect(cart.lines.single.package?.packageId, 3);
      expect(cart.piecesOf('1'), 12);
      expect(
        cart.applyPhoneItem(clientItemId: 'item-00000000000002', cartId: cart.cartId, product: milk, quantity: 1),
        PhoneItemOutcome.stockLimit,
      );
    });

    test('an item added to a resumed invoice counts as an unsaved change', () {
      final cart = PosCart();
      cart.resume(
        _suspended(),
        [_p('1')],
      );
      expect(cart.hasUnsavedChanges, isFalse);
      cart.applyPhoneItem(clientItemId: 'item-00000000000001', cartId: cart.cartId, product: _p('2'), quantity: 1);
      expect(cart.hasUnsavedChanges, isTrue);
    });
  });

  group('DesktopPosLink', () {
    late PosCart cart;
    late _FakeLinkApi api;
    late DesktopPosLink link;
    late int productLoads;
    late bool productNetworkDown;

    setUp(() async {
      cart = PosCart();
      api = _FakeLinkApi();
      productLoads = 0;
      productNetworkDown = false;
      link = DesktopPosLink(
        api: api,
        cart: cart,
        autoPoll: false,
        loadProduct: (id) async {
          productLoads++;
          if (productNetworkDown) throw const ApiException.network('down');
          return id == '404' ? null : _p(id, price: 4);
        },
        loadPackage: (id) async => null,
      );
      await link.start();
      await link.pollOnce();
    });

    tearDown(() => link.dispose());

    test('pairs, reports the open invoice, adds a delivered item and acknowledges ADDED', () async {
      expect(link.status, DesktopLinkStatus.connected);
      expect(api.polls.last.cartId, cart.cartId);
      expect(api.polls.last.accepting, isTrue);
      api.queue.add(_item('item-00000000000001', cart.cartId, q: 2));
      await link.pollOnce();
      expect(cart.lines.single.quantity, 2);
      expect(api.acks.single, {'item-00000000000001': 'ADDED'});
      expect(link.events.single.outcome, PhoneItemOutcome.added);
    });

    test('a lost acknowledgement is resent and the redelivered item is not added again', () async {
      api.queue.add(_item('item-00000000000001', cart.cartId));
      api.failAcks = 1;
      await link.pollOnce(); // added; the ack is lost
      expect(cart.lines.single.quantity, 1);
      expect(api.acks, isEmpty);
      await link.pollOnce(); // the pending ack goes first, then nothing is redelivered
      expect(api.acks.first, {'item-00000000000001': 'ADDED'});
      expect(cart.lines.single.quantity, 1);
    });

    test('a repeated poll answer (same item twice) is acknowledged without a second add', () async {
      api.queue.add(_item('item-00000000000001', cart.cartId));
      api.queue.add(_item('item-00000000000001', cart.cartId));
      await link.pollOnce();
      expect(cart.lines.single.quantity, 1);
      expect(productLoads, 1);
    });

    test('an item for an earlier invoice is acknowledged STALE_CART and nothing is added', () async {
      final old = cart.cartId;
      cart.add(_p('1'));
      cart.checkoutCompleted();
      api.queue.add(_item('item-00000000000001', old));
      await link.pollOnce();
      expect(cart.isEmpty, isTrue);
      expect(api.acks.single, {'item-00000000000001': 'STALE_CART'});
    });

    test('while a payment holds the invoice, the server is told and items are refused', () async {
      cart.add(_p('1'));
      final release = cart.holdPhoneItems();
      api.queue.add(_item('item-00000000000001', cart.cartId, productId: '2'));
      await link.pollOnce();
      expect(api.polls.last.accepting, isFalse);
      expect(api.acks.single, {'item-00000000000001': 'CART_BUSY'});
      expect(cart.lines, hasLength(1));
      release();
    });

    test('a product that no longer exists is acknowledged NOT_FOUND', () async {
      api.queue.add(_item('item-00000000000001', cart.cartId, productId: '404'));
      await link.pollOnce();
      expect(api.acks.single, {'item-00000000000001': 'NOT_FOUND'});
    });

    test('when the product cannot be loaded, nothing is acknowledged and the item comes again', () async {
      productNetworkDown = true;
      api.queue.add(_item('item-00000000000001', cart.cartId));
      await link.pollOnce();
      expect(api.acks, isEmpty);
      expect(cart.isEmpty, isTrue);
      productNetworkDown = false;
      await link.pollOnce();
      expect(cart.lines.single.quantity, 1);
      expect(api.acks.single, {'item-00000000000001': 'ADDED'});
    });

    test('a backend restart (unknown pairing) ends the link', () async {
      api.pollError = const ApiException(message: 'gone', statusCode: 404, code: 'PAIRING_NOT_FOUND');
      await link.pollOnce();
      expect(link.status, DesktopLinkStatus.closed);
      expect(link.closeReason, 'SERVER_RESTARTED');
    });

    test('a network failure keeps the link and shows the server as unreachable', () async {
      api.pollError = const ApiException.network('down');
      await link.pollOnce();
      expect(link.status, DesktopLinkStatus.connected);
      expect(link.unreachable, isTrue);
      api.pollError = null;
      await link.pollOnce();
      expect(link.unreachable, isFalse);
    });

    test('the server ending the link (phone disconnected) closes it; disconnect tells the server', () async {
      api.state = 'CLOSED';
      api.closeReason = 'PHONE_DISCONNECTED';
      await link.pollOnce();
      expect(link.status, DesktopLinkStatus.closed);
      expect(link.closeReason, 'PHONE_DISCONNECTED');
      await link.start();
      await link.disconnect();
      expect(api.disconnected, isTrue);
      expect(link.status, DesktopLinkStatus.off);
    });
  });

  group('POS screen', () {
    Future<FakeProductBackend> openPos(WidgetTester tester, {Locale? locale}) async {
      final b = FakeProductBackend();
      b.seed(name: 'Milk', barcode: '11111111', price: 5, quantity: 10, minStock: 1);
      tester.view.physicalSize = const Size(1440, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ClixSellApp(http: b.newHttp(), initialLocale: locale));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('loginUsername')), 'shini.cashier');
      await tester.enterText(find.byKey(const Key('loginPassword')), 'Cashier-Pass-1');
      await tester.tap(find.byKey(const Key('loginButton')));
      await tester.pumpAndSettle();
      return b;
    }

    PosCart cartOf(WidgetTester tester) => PosCartScope.read(tester.element(find.byType(PosPage)));

    testWidgets('Connect Mobile Device shows a QR code, then the connected state, and phone items arrive',
        (tester) async {
      final b = await openPos(tester);
      expect(find.byKey(const Key('connectMobileButton')), findsOneWidget);
      await tester.tap(find.byKey(const Key('connectMobileButton')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const Key('connectMobileDialog')), findsOneWidget);
      expect(find.byKey(const Key('pairingQr')), findsOneWidget);
      expect(find.text('http://192.168.1.20:8080/api'), findsOneWidget);
      expect(find.textContaining('Code valid for'), findsOneWidget);

      b.posLinkConnected = true;
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Phone connected'), findsWidgets); // dialog title line
      await tester.tap(find.text('Close'));
      await tester.pump(const Duration(milliseconds: 300));

      final cart = cartOf(tester);
      b.posLinkQueue.add({'clientItemId': 'item-00000000000001', 'cartId': cart.cartId, 'productId': 1, 'quantity': 2});
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 200));
      expect(cart.lines.single.quantity, 2);
      expect(b.posLinkAcks.single['outcome'], 'ADDED');
      expect(find.textContaining('From phone: Milk × 2 added'), findsOneWidget);

      // the open payment dialog holds the invoice: the server is told, nothing is added
      await tester.tap(find.byKey(const Key('completeSaleButton')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const Key('cashDialog')), findsOneWidget);
      b.posLinkQueue.add({'clientItemId': 'item-00000000000002', 'cartId': cart.cartId, 'productId': 1, 'quantity': 1});
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 200));
      expect(b.posLinkPolls.last['accepting'], isFalse);
      expect(b.posLinkAcks.last['outcome'], 'CART_BUSY');
      expect(cart.lines.single.quantity, 2);

      // complete the sale: a new invoice id; a late item for the old invoice is refused
      final paidCart = cart.cartId;
      await tester.enterText(find.byKey(const Key('cashReceivedField')), '20');
      await tester.pump();
      await tester.tap(find.byKey(const Key('cashConfirm')));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
      expect(b.sales, hasLength(1));
      expect(cart.cartId, isNot(paidCart));
      b.posLinkQueue.add({'clientItemId': 'item-00000000000003', 'cartId': paidCart, 'productId': 1, 'quantity': 1});
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 200));
      expect(b.posLinkAcks.last['outcome'], 'STALE_CART');
      expect(cart.isEmpty, isTrue);
      // stop the polling timer before the test ends
      await DesktopPosLinkScope.maybeOf(tester.element(find.byType(PosPage)))!.disconnect();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('Arabic: the button and dialog are translated and right-to-left', (tester) async {
      await openPos(tester, locale: const Locale('ar'));
      expect(find.byTooltip('ربط جهاز الجوال'), findsOneWidget);
      await tester.tap(find.byKey(const Key('connectMobileButton')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const Key('pairingQr')), findsOneWidget);
      final dir = Directionality.of(tester.element(find.byKey(const Key('connectMobileDialog'))));
      expect(dir, TextDirection.rtl);
      await tester.tap(find.byKey(const Key('mobileDisconnect')));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpWidget(const SizedBox());
    });
  });
}
