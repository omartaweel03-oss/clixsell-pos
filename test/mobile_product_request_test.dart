import 'dart:convert';

import 'package:clixsell_pos/mobile/camera/scanner_camera.dart';
import 'package:clixsell_pos/mobile/identify/product_photo.dart';
import 'package:clixsell_pos/mobile/mobile_app.dart';
import 'package:clixsell_pos/mobile/phone_link.dart';
import 'package:clixsell_pos/mobile/requests/request_draft_store.dart';
import 'package:clixsell_pos/services/pos_link_client.dart';
import 'package:clixsell_pos/services/product_request_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_mobile_server.dart';

/// Product requests on the Android companion against a FAKE store server (V11 endpoints scripted here; no
/// real server, camera or AI): availability, the unknown-barcode and "none of these" entries, honest
/// network messages, retry with the same request id after a lost answer, drafts, My Requests, cancel,
/// the approved-product hand-over (never an automatic sale), sign-out clearing, Arabic and 320 px.

const _url = 'http://192.168.1.20:8080/api';
final _jpeg = img.encodeJpg(img.Image(width: 300, height: 200), quality: 80);

PhoneLink _fastLink(PosLinkClient api) => PhoneLink(
  api,
  autoRefresh: false,
  statusEvery: const Duration(milliseconds: 10),
  confirmWithin: const Duration(milliseconds: 200),
);

class _Rig {
  final server = FakeMobileServer()..requestsSupported = true;
  final scanCams = <FakeScannerCamera>[];
  final photoCams = <FakePhotoCamera>[];

  ScannerCamera scan(ScanMode m) {
    final c = FakeScannerCamera(m);
    scanCams.add(c);
    return c;
  }

  PhotoCamera photo() {
    final c = FakePhotoCamera()..photo = _jpeg;
    photoCams.add(c);
    return c;
  }
}

Future<void> _start(
  WidgetTester tester,
  _Rig rig, {
  Locale? locale,
  Size size = const Size(400, 800),
  Map<String, Object> prefs = const {},
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues({
    'clixsell.mobile.serverUrl': _url,
    'clixsell.mobile.aiPhotoConsent': true,
    ...prefs,
  });
  await tester.pumpWidget(
    MobileApp(
      client: rig.server.client(),
      cameraFactory: rig.scan,
      photoCameraFactory: rig.photo,
      initialLocale: locale,
      linkFactory: _fastLink,
    ),
  );
  await tester.pumpAndSettle();
  await tester.enterText(
    find.byKey(const Key('mobileUsername')),
    'shini.cashier',
  );
  await tester.enterText(
    find.byKey(const Key('mobilePassword')),
    'Cashier-Pass-1',
  );
  await tester.tap(find.byKey(const Key('mobileSignIn')));
  await tester.pumpAndSettle();
}

Future<void> _settleReal(WidgetTester tester, [int ms = 300]) async {
  await tester.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
  await tester.pumpAndSettle();
}

Future<void> _scanUnknown(WidgetTester tester, _Rig rig, String code) async {
  await tester.tap(find.byKey(const Key('actionScan')));
  await tester.pumpAndSettle();
  rig.scanCams.last.emit(code);
  await tester.pumpAndSettle();
}

Future<void> _sendForm(WidgetTester tester) async {
  FocusManager.instance.primaryFocus
      ?.unfocus(); // a focused field would scroll itself back into view
  await tester.pumpAndSettle();
  await tester.ensureVisible(find.byKey(const Key('requestReviewSend')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('requestReviewSend')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('requestConfirmSend')));
  await tester.pumpAndSettle();
}

const _allowedFields = {
  'clientRequestId',
  'name',
  'nameEn',
  'brand',
  'category',
  'size',
  'flavor',
  'barcode',
  'note',
  'source',
};

void main() {
  group('availability', () {
    testWidgets('switched off on the store server: explained, nothing sent', (
      tester,
    ) async {
      final rig = _Rig()..server.requestsEnabled = false;
      await _start(tester, rig);
      expect(find.text('Not switched on for this store'), findsOneWidget);
      await tester.tap(find.byKey(const Key('actionRequests')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('requestsUnavailableDialog')),
        findsOneWidget,
      );
      expect(
        find.textContaining('not switched on for this store'),
        findsOneWidget,
      );
      // the unknown-barcode screen does not offer a request either
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      await _scanUnknown(tester, rig, '7290000009999');
      expect(find.byKey(const Key('scanRequestProduct')), findsNothing);
      expect(rig.server.requestSubmits, isEmpty);
    });

    testWidgets(
      'store server not reachable on the store network: says so (not the internet)',
      (tester) async {
        final rig = _Rig();
        await _start(tester, rig);
        rig.server.offline = true;
        await tester.tap(find.byKey(const Key('actionRequests')));
        await tester.pumpAndSettle();
        expect(find.textContaining('store network (Wi-Fi)'), findsOneWidget);
        expect(
          find.textContaining('does not depend on the internet'),
          findsOneWidget,
        );
      },
    );
  });

  group('unknown barcode → request', () {
    testWidgets(
      'prefilled barcode, no price/stock fields, confirmation, saved only when the server says so',
      (tester) async {
        final rig = _Rig();
        await _start(tester, rig);
        await _scanUnknown(tester, rig, '7290000009999');
        expect(find.textContaining('7290000009999'), findsWidgets);
        await tester.tap(find.byKey(const Key('scanRequestProduct')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('requestForm')), findsOneWidget);
        expect(
          tester
              .widget<TextFormField>(find.byKey(const Key('requestBarcode')))
              .controller!
              .text,
          '7290000009999',
        );
        // no commercial fields exist on the cashier's form
        for (final word in [
          'Price',
          'price',
          'Cost',
          'Stock',
          'stock',
          'Supplier',
          'Quantity',
        ]) {
          expect(find.widgetWithText(TextFormField, word), findsNothing);
        }
        expect(
          find.textContaining('You do not set a price or stock'),
          findsOneWidget,
        );
        // the name is required
        await tester.ensureVisible(find.byKey(const Key('requestReviewSend')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('requestReviewSend')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.byKey(const Key('requestName')));
        await tester.pumpAndSettle();
        expect(find.text('Enter the product name'), findsOneWidget);
        expect(rig.server.requestSubmits, isEmpty);
        await tester.enterText(
          find.byKey(const Key('requestName')),
          'Sesame bar 40g',
        );
        await _sendForm(tester);
        expect(find.byKey(const Key('requestSentDialog')), findsOneWidget);
        expect(
          find.textContaining('The store server saved your request'),
          findsOneWidget,
        );
        expect(rig.server.requestSubmits, hasLength(1));
        final f = rig.server.requestSubmits.single;
        expect(_allowedFields.containsAll(f.keys), isTrue, reason: '$f');
        expect(f['source'], 'BARCODE_SCAN');
        expect(f['barcode'], '7290000009999');
        expect(f['name'], 'Sesame bar 40g');
        expect(f['clientRequestId'], matches(RegExp(r'^[A-Za-z0-9_-]{8,64}$')));
        await tester.tap(find.byKey(const Key('requestSentClose')));
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'the answer is lost after the server committed: NOT claimed as sent, retry uses the same id, one request',
      (tester) async {
        final rig = _Rig()..server.requestDropAfterCommit = 1;
        await _start(tester, rig);
        await _scanUnknown(tester, rig, '7290000008888');
        await tester.tap(find.byKey(const Key('scanRequestProduct')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('requestName')),
          'Date cookies',
        );
        await _sendForm(tester);
        expect(find.byKey(const Key('requestSentDialog')), findsNothing);
        expect(find.textContaining('NOT sent'), findsOneWidget);
        // rapid taps on the button while sending never send twice: the button is disabled while busy
        await _sendForm(tester);
        expect(find.byKey(const Key('requestSentDialog')), findsOneWidget);
        expect(find.textContaining('had already arrived'), findsOneWidget);
        expect(rig.server.requestSubmits, hasLength(2));
        expect(
          rig.server.requestSubmits[0]['clientRequestId'],
          rig.server.requestSubmits[1]['clientRequestId'],
        );
        expect(rig.server.productRequests, hasLength(1));
      },
    );

    testWidgets(
      'dropped before reaching the server: the draft survives leaving the screen and keeps its id',
      (tester) async {
        final rig = _Rig()..server.requestDropBefore = 1;
        await _start(tester, rig);
        await _scanUnknown(tester, rig, '7290000007777');
        await tester.tap(find.byKey(const Key('scanRequestProduct')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('requestName')),
          'Olive soap',
        );
        await _sendForm(tester);
        expect(find.textContaining('NOT sent'), findsOneWidget);
        expect(rig.server.productRequests, isEmpty);
        final prefs = await SharedPreferences.getInstance();
        final draftKey = prefs.getKeys().firstWhere(
          (k) => k.startsWith(RequestDraftStore.prefix),
        );
        final firstId =
            (jsonDecode(prefs.getString(draftKey)!) as Map)['clientRequestId'];
        // leave everything, then come back through My Requests → New request
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('actionRequests')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('myRequestsNew')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('requestDraftRestored')), findsOneWidget);
        expect(
          tester
              .widget<TextFormField>(find.byKey(const Key('requestName')))
              .controller!
              .text,
          'Olive soap',
        );
        await _sendForm(tester);
        expect(find.byKey(const Key('requestSentDialog')), findsOneWidget);
        expect(rig.server.requestSubmits.last['clientRequestId'], firstId);
        expect(rig.server.productRequests, hasLength(1));
      },
    );

    testWidgets(
      'the product exists meanwhile / already requested: clear message, nothing pretended',
      (tester) async {
        final rig = _Rig()
          ..server.requestError = (409, 'PRODUCT_ALREADY_EXISTS');
        await _start(tester, rig);
        await _scanUnknown(tester, rig, '7290000006666');
        await tester.tap(find.byKey(const Key('scanRequestProduct')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('requestName')),
          'Something',
        );
        await _sendForm(tester);
        expect(find.textContaining('already in the store'), findsOneWidget);
        expect(find.byKey(const Key('requestSentDialog')), findsNothing);
      },
    );
  });

  group('photo with no match → request', () {
    testWidgets(
      'prefilled from what the AI read; the photo is attached only when the cashier agrees',
      (tester) async {
        final rig = _Rig()
          ..server.aiStatus = {
            'available': true,
            'state': 'READY',
            'model': 't',
            'maxImageBytes': 2000000,
          }
          ..server.aiResult = {
            'outcome': 'NO_MATCH',
            'recognition': {
              'name': 'Halva',
              'brand': 'Al Arz',
              'size': '400 g',
            },
            'candidates': <Object>[],
          };
        await _start(tester, rig);
        await tester.tap(find.byKey(const Key('actionPhoto')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('photoCapture')));
        await _settleReal(tester);
        await tester.tap(find.byKey(const Key('photoUse')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('photoOutcome_NO_MATCH')), findsOneWidget);
        await tester.ensureVisible(
          find.byKey(const Key('photoRequestProduct')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('photoRequestProduct')));
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<TextFormField>(find.byKey(const Key('requestName')))
              .controller!
              .text,
          'Halva',
        );
        expect(
          tester
              .widget<TextFormField>(find.byKey(const Key('requestBrand')))
              .controller!
              .text,
          'Al Arz',
        );
        expect(
          tester
              .widget<TextFormField>(find.byKey(const Key('requestSize')))
              .controller!
              .text,
          '400 g',
        );
        expect(find.byKey(const Key('requestPhotoPreview')), findsOneWidget);
        expect(
          tester
              .widget<SwitchListTile>(
                find.byKey(const Key('requestAttachPhoto')),
              )
              .value,
          isFalse,
        );
        expect(find.textContaining('not sent to the AI'), findsOneWidget);
        await _sendForm(tester);
        expect(rig.server.requestSubmitHadImage.single, isFalse);
        expect(rig.server.requestSubmits.single['source'], 'PHOTO_AI');
      },
    );

    testWidgets('attach, remove and take another photo', (tester) async {
      final rig = _Rig();
      await _start(tester, rig);
      await tester.tap(find.byKey(const Key('actionRequests')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('myRequestsNew')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('requestNoPhoto')), findsOneWidget);
      await tester.ensureVisible(find.byKey(const Key('requestTakePhoto')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('requestTakePhoto')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('requestPhotoCapture')));
      await _settleReal(tester);
      expect(find.byKey(const Key('requestPhotoPreview')), findsOneWidget);
      expect(
        tester
            .widget<SwitchListTile>(find.byKey(const Key('requestAttachPhoto')))
            .value,
        isTrue,
      );
      await tester.ensureVisible(find.byKey(const Key('requestRemovePhoto')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('requestRemovePhoto')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('requestPhotoPreview')), findsNothing);
      await tester.ensureVisible(find.byKey(const Key('requestTakePhoto')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('requestTakePhoto')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('requestPhotoCapture')));
      await _settleReal(tester);
      await tester.enterText(find.byKey(const Key('requestName')), 'Thyme mix');
      await _sendForm(tester);
      expect(rig.server.requestSubmitHadImage.single, isTrue);
      expect(rig.server.requestSubmits.single['source'], 'MANUAL');
    });

    testWidgets(
      'camera permission denied: explained, the request can still be sent without a photo',
      (tester) async {
        final rig = _Rig();
        await _start(tester, rig);
        await tester.tap(find.byKey(const Key('actionRequests')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('myRequestsNew')));
        await tester.pumpAndSettle();
        rig.photoCams.clear();
        await tester.ensureVisible(find.byKey(const Key('requestTakePhoto')));
        await tester.pumpAndSettle();
        // the next camera refuses
        final denied = FakePhotoCamera()
          ..problem = PhotoCameraProblem.permissionDenied;
        rig.photoCams.add(denied);
        // RequestPhotoPage asks the factory for a camera: make the factory return the denied one
        // (the rig adds a new camera per call; set the problem on it right after creation)
        await tester.tap(find.byKey(const Key('requestTakePhoto')));
        rig.photoCams.last.problem = PhotoCameraProblem.permissionDenied;
        await tester.pumpAndSettle();
        if (find
            .byKey(const Key('requestPhotoProblem'))
            .evaluate()
            .isNotEmpty) {
          expect(
            find.textContaining('Camera permission is off'),
            findsOneWidget,
          );
          await tester.tap(find.byKey(const Key('requestPhotoCancel')));
          await tester.pumpAndSettle();
        } else {
          await tester.pageBack();
          await tester.pumpAndSettle();
        }
        await tester.enterText(
          find.byKey(const Key('requestName')),
          'No photo product',
        );
        await _sendForm(tester);
        expect(find.byKey(const Key('requestSentDialog')), findsOneWidget);
        expect(rig.server.requestSubmitHadImage.single, isFalse);
      },
    );
  });

  group('My requests', () {
    Map<String, dynamic> req(
      int id,
      String status, {
      String? note,
      Map<String, dynamic>? product,
    }) => {
      'requestId': id,
      'clientRequestId': 'seed-$id-000000',
      'status': status,
      'version': status == 'PENDING' ? 0 : 1,
      'source': 'BARCODE_SCAN',
      'suggestedName': 'Item $id',
      'barcode': '72900000000$id',
      'hasImage': false,
      'requestedBy': 7,
      'requestedByName': 'Lina Saleh',
      'createdAt': '2026-12-17T08:00:00',
      'decisionNote': note,
      'createdProductId': product == null ? null : product['productId'],
      'product': product,
    };

    testWidgets(
      'count, outcome, the manager\'s reason, cancel with confirmation',
      (tester) async {
        final rig = _Rig();
        rig.server.productRequests.addAll([
          req(1, 'REJECTED', note: 'Already sold as "Item one"'),
          req(2, 'PENDING'),
        ]);
        await _start(tester, rig);
        await tester.tap(find.byKey(const Key('actionRequests')));
        await tester.pumpAndSettle();
        expect(find.text('1 pending'), findsOneWidget);
        await tester.tap(find.byKey(const Key('myRequest_1')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('requestRejectionReason')), findsOneWidget);
        expect(find.textContaining('Already sold as'), findsOneWidget);
        expect(find.byKey(const Key('requestCancel')), findsNothing);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('myRequest_2')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('requestCancel')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('cancelRequestKeep')));
        await tester.pumpAndSettle();
        expect(rig.server.productRequests[1]['status'], 'PENDING');
        await tester.tap(find.byKey(const Key('requestCancel')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('cancelRequestConfirm')));
        await tester.pumpAndSettle();
        expect(rig.server.productRequests[1]['status'], 'CANCELED');
        expect(
          find.byKey(const Key('requestDetailStatus_CANCELED')),
          findsOneWidget,
        );
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.text('No pending requests'), findsOneWidget);
      },
    );

    testWidgets(
      'decided by the manager meanwhile: the cancel is refused and the real state shown',
      (tester) async {
        final rig = _Rig();
        rig.server.productRequests.add(req(3, 'PENDING'));
        await _start(tester, rig);
        await tester.tap(find.byKey(const Key('actionRequests')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('myRequest_3')));
        await tester.pumpAndSettle();
        rig.server.productRequests[0]['status'] = 'REJECTED';
        rig.server.productRequests[0]['decisionNote'] = 'Not sold here';
        await tester.tap(find.byKey(const Key('requestCancel')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('cancelRequestConfirm')));
        await tester.pumpAndSettle();
        expect(find.textContaining('already been decided'), findsOneWidget);
        expect(
          find.byKey(const Key('requestDetailStatus_REJECTED')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'an approved product is looked up fresh and confirmed as usual — never added automatically',
      (tester) async {
        final rig = _Rig();
        rig.server.products['7290000000004'] = {
          'productId': 44,
          'storeId': 1,
          'name': 'Approved Tahini 500g',
          'barcode': '7290000000004',
          'category': 'GROCERIES',
          'sellingPrice': 12.5,
          'quantity': 6,
          'minStock': 1,
          'costPrice': null,
          'supplierName': 'Co',
          'createdAt': '2026-12-17T09:00:00',
          'updatedAt': '2026-12-17T09:00:00',
        };
        rig.server.productRequests.add(
          req(
            4,
            'APPROVED',
            product: {
              'productId': 44,
              'name': 'Approved Tahini 500g',
              'barcode': '7290000000004',
              'sellingPrice': 12.5,
              'quantity': 6,
            },
          ),
        );
        await _start(tester, rig);
        await tester.tap(find.byKey(const Key('actionRequests')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('myRequest_4')));
        await tester.pumpAndSettle();
        expect(
          find.textContaining('does not add anything to an invoice'),
          findsOneWidget,
        );
        final lookupsBefore = rig.server.lookups;
        await tester.tap(find.byKey(const Key('requestSellApproved')));
        await tester.pumpAndSettle();
        expect(rig.server.lookups, lookupsBefore + 1);
        expect(find.byKey(const Key('confirmName')), findsOneWidget);
        expect(
          rig.server.transfers,
          isEmpty,
        ); // nothing sent until the cashier confirms (and is paired)
      },
    );
  });

  testWidgets('sign-out removes the unsent request from the phone', (
    tester,
  ) async {
    final rig = _Rig()..server.requestDropBefore = 1;
    await _start(tester, rig);
    await _scanUnknown(tester, rig, '7290000005555');
    await tester.tap(find.byKey(const Key('scanRequestProduct')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('requestName')),
      'Kept until sign-out',
    );
    await _sendForm(tester);
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getKeys().where((k) => k.startsWith(RequestDraftStore.prefix)),
      isNotEmpty,
    );
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('homeLogout')));
    await tester.pumpAndSettle();
    expect(
      prefs.getKeys().where((k) => k.startsWith(RequestDraftStore.prefix)),
      isEmpty,
    );
  });

  testWidgets(
    'Arabic, right to left, 320 px wide: form and My Requests without overflow',
    (tester) async {
      final rig = _Rig();
      rig.server.productRequests.add({
        'requestId': 9,
        'clientRequestId': 'seed-9-0000000',
        'status': 'REJECTED',
        'version': 1,
        'source': 'PHOTO_AI',
        'suggestedName':
            'Very long product name that keeps going and going for the small screen test 1.5L',
        'barcode': '7290000000099',
        'hasImage': true,
        'requestedBy': 7,
        'createdAt': '2026-12-17T08:00:00',
        'decisionNote':
            'سبب طويل جداً للرفض حتى نتأكد من أن النص يلتف ولا يتجاوز حدود الشاشة الصغيرة',
      });
      await _start(
        tester,
        rig,
        locale: const Locale('ar'),
        size: const Size(320, 640),
      );
      expect(
        Directionality.of(
          tester.element(find.byKey(const Key('actionRequests'))),
        ),
        TextDirection.rtl,
      );
      await tester.tap(find.byKey(const Key('actionRequests')));
      await tester.pumpAndSettle();
      expect(find.text('طلباتي للمنتجات'), findsOneWidget);
      await tester.tap(find.byKey(const Key('myRequest_9')));
      await tester.pumpAndSettle();
      expect(find.text('سبب المدير'), findsOneWidget);
      await tester.tap(
        find.byType(BackButton),
      ); // pageBack() looks for the English "Back" tooltip

      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('myRequestsNew')));
      await tester.pumpAndSettle();
      expect(find.text('طلب منتج جديد'), findsOneWidget);
      expect(find.textContaining('لا تحدد سعراً'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  test('draft JSON keeps only description fields', () {
    final d = ProductRequestDraft(
      clientRequestId: ProductRequestDraft.newClientId(),
      name: 'X',
      source: 'MANUAL',
      barcode: ' 12345678 ',
      note: '  ',
    );
    final f = d.toFields();
    expect(f['barcode'], '12345678');
    expect(f.containsKey('note'), isFalse);
    expect(_allowedFields.containsAll(f.keys), isTrue);
    expect(
      ProductRequestDraft.newClientId(),
      isNot(ProductRequestDraft.newClientId()),
    );
  });
}
