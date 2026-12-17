import 'dart:typed_data';

import 'package:clixsell_pos/screens/requests/product_requests_page.dart';
import 'package:clixsell_pos/services/api_http.dart';
import 'package:clixsell_pos/services/product_request_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

/// The Store Admin's review page against a FAKE product-request API (no server): filters, the proposed vs
/// authoritative data, similarity warnings, validation, the final review, approve / reject, a request changed
/// by someone else, Arabic right-to-left and a 320 px window.

ProductRequestSummary _sum(int id, {String status = 'PENDING', int version = 0, String? barcode, bool image = false}) =>
    ProductRequestSummary(
      requestId: id,
      status: status,
      version: version,
      source: barcode == null ? 'MANUAL' : 'BARCODE_SCAN',
      suggestedName: 'Sesame bar $id',
      suggestedBrand: 'Al Arz',
      suggestedSize: '40 g',
      barcode: barcode,
      hasImage: image,
      requestedBy: 7,
      requestedByName: 'Lina Saleh',
      createdAt: '2026-12-17T08:0$id:00',
    );

class _FakeApi implements ProductRequestApi {
  final Map<int, ProductRequestSummary> items = {
    1: _sum(1, barcode: '7290000001111', image: true),
    2: _sum(2),
    3: _sum(3, status: 'REJECTED', version: 1),
  };
  final approvals = <(int, Map<String, dynamic>)>[];
  final rejections = <(int, int, String)>[];
  ApiException? nextError;
  List<SimilarProduct> similar = const [
    SimilarProduct(
      productId: 40,
      name: 'Sesame bar 40g (Al Arz)',
      barcode: '7290000004040',
      score: 91,
      level: 'STRONG',
      reasons: ['same brand', 'same size 40 g'],
    ),
  ];
  final queries = <String?>[];

  @override
  Future<ProductRequestsAvailability> availability() async =>
      const ProductRequestsAvailability(state: 'ENABLED', canReview: true);

  @override
  Future<ProductRequestPage> store({String? status, String? query, int page = 0, int size = 20}) async {
    queries.add(status);
    final list = items.values
        .where((r) => status == null || r.status == status)
        .where((r) => query == null || query.isEmpty || r.suggestedName.contains(query))
        .toList()
      ..sort((a, b) => b.requestId.compareTo(a.requestId));
    return ProductRequestPage(items: list, page: 0, size: size, total: list.length);
  }

  @override
  Future<ProductRequestDetail> detail(int id) async => ProductRequestDetail(
    request: items[id]!,
    note: 'Customers ask for it',
    events: const [ProductRequestEvent(action: 'SUBMITTED', actorName: 'Lina Saleh', createdAt: '2026-12-17T08:00:00')],
    similarProducts: items[id]!.isPending ? similar : const [],
  );

  @override
  Future<Uint8List> image(int id) async => Uint8List.fromList(_png);

  @override
  Future<ProductRequestSummary> approve(int id, ProductRequestApproval a) async {
    final e = nextError;
    if (e != null) {
      nextError = null;
      throw e;
    }
    approvals.add((id, a.toJson()));
    final r = items[id]!;
    items[id] = _sum(id, status: 'APPROVED', version: r.version + 1, barcode: a.barcode ?? '2000000000017');
    return items[id]!;
  }

  @override
  Future<ProductRequestSummary> reject(int id, int version, String reason) async {
    rejections.add((id, version, reason));
    items[id] = _sum(id, status: 'REJECTED', version: version + 1);
    return items[id]!;
  }

  @override
  Future<ProductRequestSummary> cancel(int id, int version) => throw UnimplementedError();
  @override
  Future<ProductRequestPage> mine({String? status, int page = 0, int size = 20}) => throw UnimplementedError();
  @override
  Future<int> pendingCount() async => items.values.where((r) => r.isPending).length;
  @override
  Future<SubmitOutcome> submit(ProductRequestDraft draft, Uint8List? photo) => throw UnimplementedError();
}

// a 1x1 PNG
const _png = [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01,
  0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0xF8, 0xCF, 0xC0, 0xF0, 0x1F, 0x00, 0x05, 0x00, 0x01, 0xFF, 0x89, 0x99, 0x3D, 0x1D, 0x00, 0x00,
  0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
];

Future<_FakeApi> _pump(WidgetTester tester, {Size size = const Size(1280, 900), Locale locale = const Locale('en')}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final api = _FakeApi();
  await tester.pumpWidget(
    MaterialApp(
      locale: locale,
      supportedLocales: const [Locale('en'), Locale('ar')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: Scaffold(body: ProductRequestsPage(api: api)),
    ),
  );
  await tester.pumpAndSettle();
  return api;
}

Future<void> _tapVisible(WidgetTester tester, Key key) async {
  await tester.ensureVisible(find.byKey(key));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(key));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('pending first; filters; the review shows proposed data, photo and similar products', (tester) async {
    final api = await _pump(tester);
    expect(find.byKey(const Key('requestRow_1')), findsOneWidget);
    expect(find.byKey(const Key('requestRow_2')), findsOneWidget);
    expect(find.byKey(const Key('requestRow_3')), findsNothing); // decided: not in "Pending"
    await tester.tap(find.byKey(const Key('requestFilter_ALL')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('requestRow_3')), findsOneWidget);
    expect(api.queries.last, isNull);
    await tester.tap(find.byKey(const Key('requestFilter_PENDING')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('requestSelectHint')), findsOneWidget);
    await tester.tap(find.byKey(const Key('requestRow_1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('reviewProposed')), findsOneWidget);
    expect(find.textContaining('not verified'), findsOneWidget);
    expect(find.byKey(const Key('reviewPhoto')), findsOneWidget);
    expect(find.textContaining('never synced'), findsOneWidget);
    expect(find.byKey(const Key('reviewSimilar_40')), findsOneWidget);
    expect(find.textContaining('A warning only'), findsWidgets);
    // the barcode the cashier scanned is prefilled, but every commercial field is the manager's to enter
    expect(tester.widget<TextFormField>(find.byKey(const Key('approveBarcode'))).controller!.text, '7290000001111');
    expect(tester.widget<TextFormField>(find.byKey(const Key('approvePrice'))).controller!.text, isEmpty);
    expect(tester.widget<TextFormField>(find.byKey(const Key('approveQty'))).controller!.text, '0');
  });

  testWidgets('approve: validation, final review, one call with the authoritative data', (tester) async {
    final api = await _pump(tester);
    await tester.tap(find.byKey(const Key('requestRow_1')));
    await tester.pumpAndSettle();
    await _tapVisible(tester, const Key('approveButton'));
    expect(find.byKey(const Key('approveReviewDialog')), findsNothing); // price, category, supplier missing
    expect(api.approvals, isEmpty);
    await tester.ensureVisible(find.byKey(const Key('approveCategory')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('approveCategory')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Snacks').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('approvePrice')), '4.50');
    await tester.enterText(find.byKey(const Key('approveCost')), '3');
    await tester.enterText(find.byKey(const Key('approveQty')), '12');
    await tester.enterText(find.byKey(const Key('approveSupplier')), 'Main Supplier');
    await _tapVisible(tester, const Key('approveButton'));
    expect(find.byKey(const Key('approveReviewDialog')), findsOneWidget);
    expect(find.textContaining('Opening stock: 12'), findsOneWidget);
    await tester.tap(find.byKey(const Key('approveReviewCancel')));
    await tester.pumpAndSettle();
    expect(api.approvals, isEmpty);
    await _tapVisible(tester, const Key('approveButton'));
    await tester.tap(find.byKey(const Key('approveReviewConfirm')));
    await tester.pumpAndSettle();
    expect(api.approvals, hasLength(1));
    final body = api.approvals.single.$2;
    expect(body['version'], 0);
    expect(body['barcode'], '7290000001111');
    expect(body['generateBarcode'], isFalse);
    expect(body['category'], 'snacks');
    expect(body['sellingPrice'], 4.5);
    expect(body['openingQuantity'], 12);
    expect(body['useRequestPhoto'], isFalse); // the photo is used only when the manager says so
    expect(find.byKey(const Key('reviewInfo')), findsOneWidget);
    expect(find.byKey(const Key('reviewStatus_APPROVED')), findsOneWidget);
  });

  testWidgets('no barcode: generate one; changed by someone else: reloaded and explained', (tester) async {
    final api = await _pump(tester);
    await tester.tap(find.byKey(const Key('requestRow_2')));
    await tester.pumpAndSettle();
    expect(tester.widget<CheckboxListTile>(find.byKey(const Key('approveGenerate'))).value, isTrue);
    expect(find.byKey(const Key('approveBarcode')), findsNothing);
    await tester.ensureVisible(find.byKey(const Key('approveCategory')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('approveCategory')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Groceries').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('approvePrice')), '2');
    await tester.enterText(find.byKey(const Key('approveSupplier')), 'Co');
    api.nextError = const ApiException(statusCode: 409, code: 'PRODUCT_REQUEST_CHANGED', message: 'changed');
    await _tapVisible(tester, const Key('approveButton'));
    await tester.tap(find.byKey(const Key('approveReviewConfirm')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Someone changed this request'), findsOneWidget);
    expect(api.approvals, isEmpty);
    await _tapVisible(tester, const Key('approveButton'));
    await tester.tap(find.byKey(const Key('approveReviewConfirm')));
    await tester.pumpAndSettle();
    expect(api.approvals.single.$2['generateBarcode'], isTrue);
    expect(api.approvals.single.$2.containsKey('barcode'), isFalse);
  });

  testWidgets('reject needs a reason (3-300) and sends the current version', (tester) async {
    final api = await _pump(tester);
    await tester.tap(find.byKey(const Key('requestRow_2')));
    await tester.pumpAndSettle();
    await _tapVisible(tester, const Key('rejectButton'));
    await tester.enterText(find.byKey(const Key('rejectReason')), 'no');
    await tester.tap(find.byKey(const Key('rejectConfirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('rejectDialog')), findsOneWidget);
    expect(api.rejections, isEmpty);
    await tester.enterText(find.byKey(const Key('rejectReason')), 'Already sold as "Sesame bar 40g"');
    await tester.tap(find.byKey(const Key('rejectConfirm')));
    await tester.pumpAndSettle();
    expect(api.rejections.single, (2, 0, 'Already sold as "Sesame bar 40g"'));
    expect(find.byKey(const Key('reviewStatus_REJECTED')), findsOneWidget);
    expect(find.byKey(const Key('approveButton')), findsNothing);
  });

  testWidgets('Arabic, right to left, 320 px: list, then the review on its own screen, no overflow', (tester) async {
    await _pump(tester, size: const Size(320, 640), locale: const Locale('ar'));
    expect(find.text('طلبات المنتجات'), findsWidgets);
    expect(Directionality.of(tester.element(find.byKey(const Key('requestRow_1')))), TextDirection.rtl);
    await tester.tap(find.byKey(const Key('requestRow_1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('requestReview')), findsOneWidget);
    expect(find.text('مقترح من الكاشير (غير مُتحقق منه)'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('approveButton')));
    await tester.pumpAndSettle();
    expect(find.text('موافقة وإضافة المنتج'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('large text (2x) at 1024 px: still usable', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await _pump(tester, size: const Size(1024, 768));
    await tester.tap(find.byKey(const Key('requestRow_1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('requestReview')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
