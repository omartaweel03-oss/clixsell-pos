import 'dart:async';

import 'package:clixsell_pos/mobile/camera/scanner_camera.dart';
import 'package:clixsell_pos/mobile/identify/product_photo.dart';
import 'package:clixsell_pos/mobile/mobile_app.dart';
import 'package:clixsell_pos/mobile/phone_link.dart';
import 'package:clixsell_pos/services/pos_link_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_mobile_server.dart';

/// Photo product identification on the Android companion, end to end against a FAKE store server
/// (scripted AI answers; no AI service, no key, no real camera): availability from the server, consent,
/// camera lifecycle, review, identify, results, errors and retries, and the hand-over to the normal
/// confirmation + invoice transfer.

const _url = 'http://192.168.1.20:8080/api';

final _ready = {
  'available': true,
  'state': 'READY',
  'model': 'test-model',
  'maxImageBytes': 2000000,
};

Map<String, dynamic> _gelJson() => {
  'productId': 7,
  'storeId': 1,
  'name': 'Shower Gel 500ml',
  'barcode': '2009100000505',
  'category': 'OTHER',
  'sellingPrice': 9.9,
  'quantity': 4,
  'minStock': 1,
  'costPrice': null,
  'supplierName': 'Co',
  'createdAt': '2026-01-01T10:00:00',
  'updatedAt': '2026-01-01T10:00:00',
};

Map<String, dynamic> _cand(
  int id,
  String name,
  String barcode, {
  int score = 88,
  String level = 'STRONG',
  int qty = 4,
  List<String> reasons = const ['same brand', 'same size 500 ml'],
  List<String> conflicts = const [],
}) => {
  'productId': id,
  'name': name,
  'barcode': barcode,
  'category': 'Personal care',
  'sellingPrice': 9.9,
  'quantity': qty,
  'score': score,
  'level': level,
  'reasons': reasons,
  'conflicts': conflicts,
};

Map<String, dynamic> _matched() => {
  'outcome': 'MATCHED',
  'recognition': {'name': 'Shower Gel', 'brand': 'Dove', 'size': '500 ml'},
  'candidates': [_cand(7, 'Shower Gel 500ml', '2009100000505')],
};

final _jpeg = img.encodeJpg(img.Image(width: 300, height: 200), quality: 80);

PhoneLink _fastLink(PosLinkClient api) => PhoneLink(
  api,
  autoRefresh: false,
  statusEvery: const Duration(milliseconds: 10),
  confirmWithin: const Duration(milliseconds: 200),
);

class _Rig {
  _Rig() {
    server.products['2009100000505'] = _gelJson();
  }

  final server = FakeMobileServer();
  final photoCams = <FakePhotoCamera>[];
  final scanCams = <FakeScannerCamera>[];
  PhotoCameraProblem? cameraProblem;

  PhotoCamera photo() {
    final c = FakePhotoCamera()
      ..problem = cameraProblem
      ..photo = _jpeg;
    photoCams.add(c);
    return c;
  }

  ScannerCamera scan(ScanMode m) {
    final c = FakeScannerCamera(m);
    scanCams.add(c);
    return c;
  }
}

Future<void> _start(
  WidgetTester tester,
  _Rig rig, {
  Locale? locale,
  Size size = const Size(400, 800),
  bool consented = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues({
    'clixsell.mobile.serverUrl': _url,
    if (consented) 'clixsell.mobile.aiPhotoConsent': true,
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

/// Lets real async work finish (the photo is prepared in a background isolate).
Future<void> _settleReal(WidgetTester tester, [int ms = 300]) async {
  await tester.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
  await tester.pumpAndSettle();
}

Future<void> _openPhoto(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('actionPhoto')));
  await tester.pumpAndSettle();
}

Future<void> _takeAndSend(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('photoCapture')));
  await _settleReal(tester);
  expect(find.byKey(const Key('photoReviewImage')), findsOneWidget);
  await tester.tap(find.byKey(const Key('photoUse')));
  await tester.pumpAndSettle();
}

void main() {
  group('availability comes from the store server', () {
    testWidgets(
      'no key on the server: the action says so, explains why, and never opens the camera',
      (tester) async {
        final rig = _Rig();
        await _start(tester, rig);
        expect(find.text('Not set up on the store server'), findsOneWidget);
        await _openPhoto(tester);
        expect(find.byKey(const Key('aiUnavailableDialog')), findsOneWidget);
        expect(
          find.textContaining('add the AI key on the server'),
          findsOneWidget,
        );
        expect(
          find.textContaining('Barcode scanning works as usual'),
          findsOneWidget,
        );
        expect(rig.photoCams, isEmpty);
        expect(rig.server.aiRequestIds, isEmpty);
        // barcode scanning is untouched
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('actionScan')));
        await tester.pumpAndSettle();
        rig.scanCams.last.emit('2009100000505');
        await tester.pumpAndSettle();
        expect(find.text('Shower Gel 500ml'), findsWidgets);
      },
    );

    testWidgets(
      'an older server without the AI endpoint, a refused key, and a server that becomes ready',
      (tester) async {
        final rig = _Rig()..server.aiMissing = true;
        await _start(tester, rig);
        expect(find.text('Needs a newer store server'), findsOneWidget);
        rig.server
          ..aiMissing = false
          ..aiStatus = {
            'available': false,
            'state': 'KEY_REFUSED',
            'model': 'm',
          };
        await _openPhoto(tester);
        expect(
          find.textContaining('refused the server\'s key'),
          findsOneWidget,
        );
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
        rig.server.aiStatus = _ready; // checked again at every tap
        await _openPhoto(tester);
        expect(find.byKey(const Key('aiConsentDialog')), findsOneWidget);
      },
    );
  });

  group('consent', () {
    testWidgets(
      'shown before the first photo; Cancel sends nothing; accepted once, remembered',
      (tester) async {
        final rig = _Rig()..server.aiStatus = _ready;
        await _start(tester, rig);
        await _openPhoto(tester);
        expect(find.byKey(const Key('aiConsentDialog')), findsOneWidget);
        expect(
          find.textContaining('external AI service (Google Gemini)'),
          findsOneWidget,
        );
        expect(find.textContaining('Location data is removed'), findsOneWidget);
        await tester.tap(find.byKey(const Key('aiConsentCancel')));
        await tester.pumpAndSettle();
        expect(rig.photoCams, isEmpty);

        await _openPhoto(tester);
        await tester.tap(find.byKey(const Key('aiConsentAccept')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('fakePhotoCamera')), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await _openPhoto(tester);
        expect(find.byKey(const Key('aiConsentDialog')), findsNothing);
        expect(find.byKey(const Key('fakePhotoCamera')), findsOneWidget);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getBool('clixsell.mobile.aiPhotoConsent'), isTrue);
      },
    );
  });

  group('photo → suggestions → confirmation', () {
    testWidgets(
      'matched: the real product of the store, its database price; choose → confirm → sent to the desktop invoice',
      (tester) async {
        final rig = _Rig()..server.aiStatus = _ready;
        rig.server.aiResult = _matched();
        await _start(tester, rig, consented: true);
        // pair with the desktop first (the normal pairing)
        await tester.tap(find.byKey(const Key('actionPair')));
        await tester.pumpAndSettle();
        rig.scanCams.last.emit(
          'CLIXSELL-PAIR:1:pairing-0000000000000001:secret-00000000000001',
        );
        await tester.pumpAndSettle();

        await _openPhoto(tester);
        final cam = rig.photoCams.single;
        expect(cam.isOpen, isTrue);
        await _takeAndSend(tester);
        expect(cam.isOpen, isFalse, reason: 'camera released after the photo');
        expect(find.byKey(const Key('photoOutcome_MATCHED')), findsOneWidget);
        expect(find.text('Shower Gel 500ml'), findsOneWidget);
        expect(find.text('₪ 9.90'), findsOneWidget);
        expect(find.text('Strong'), findsOneWidget);
        expect(find.textContaining('Match score 88/100'), findsOneWidget);
        expect(find.textContaining('not a probability'), findsOneWidget);
        expect(find.textContaining('The AI read:'), findsOneWidget);
        // the upload was the prepared photo with a request id
        expect(rig.server.aiRequestIds.single, startsWith('ph-'));

        final lookupsBefore = rig.server.lookups;
        await tester.tap(find.byKey(const Key('photoChoose_7')));
        await tester.pumpAndSettle();
        expect(
          rig.server.lookups,
          lookupsBefore + 1,
          reason: 'fresh product data from the store',
        );
        expect(find.byKey(const Key('confirmSend')), findsOneWidget);
        expect(
          rig.server.transfers,
          isEmpty,
          reason: 'nothing sent before the cashier confirms',
        );
        await tester.tap(find.byKey(const Key('confirmSend')));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 400)),
        );
        await tester.pumpAndSettle();
        expect(rig.server.transfers, hasLength(1));
        expect(rig.server.transfers.single['productId'], 7);
      },
    );

    testWidgets(
      'ambiguous: several candidates with conflicts; out of stock is shown; a changed product is not confirmed',
      (tester) async {
        final rig = _Rig()..server.aiStatus = _ready;
        rig.server.aiResult = {
          'outcome': 'AMBIGUOUS',
          'recognition': {'name': 'Shower Gel', 'size': '1 l'},
          'candidates': [
            _cand(
              7,
              'Shower Gel 500ml',
              '2009100000505',
              score: 52,
              level: 'WEAK',
              qty: 0,
              conflicts: ['different size: photo 1 l, product 500 ml'],
            ),
            _cand(
              9,
              'Shower Gel Kids 1L',
              '2009100000999',
              score: 50,
              level: 'WEAK',
            ),
          ],
        };
        await _start(tester, rig, consented: true);
        await _openPhoto(tester);
        await _takeAndSend(tester);
        expect(find.byKey(const Key('photoOutcome_AMBIGUOUS')), findsOneWidget);
        expect(find.byKey(const Key('photoCandidate_7')), findsOneWidget);
        expect(find.byKey(const Key('photoCandidate_9')), findsOneWidget);
        expect(find.text('Out of stock'), findsOneWidget);
        expect(find.textContaining('different size'), findsOneWidget);
        // candidate 9's barcode is not in the store any more → no confirmation screen
        await tester.tap(find.byKey(const Key('photoChoose_9')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('photoChooseError')), findsOneWidget);
        expect(find.byKey(const Key('confirmSend')), findsNothing);
      },
    );

    testWidgets(
      'no match / not a product: honest messages, no candidates, barcode instead',
      (tester) async {
        final rig = _Rig()..server.aiStatus = _ready;
        rig.server.aiResult = {
          'outcome': 'NO_MATCH',
          'recognition': {'name': 'Energy Drink'},
          'candidates': <Object>[],
        };
        await _start(tester, rig, consented: true);
        await _openPhoto(tester);
        await _takeAndSend(tester);
        expect(find.byKey(const Key('photoOutcome_NO_MATCH')), findsOneWidget);
        expect(
          find.textContaining('No matching product in this store'),
          findsOneWidget,
        );
        expect(find.byKey(const Key('confirmSend')), findsNothing);

        rig.server.aiResult = {
          'outcome': 'NOT_A_PRODUCT',
          'recognition': null,
          'candidates': <Object>[],
        };
        await tester.tap(find.byKey(const Key('photoNew')));
        await tester.pumpAndSettle();
        expect(
          rig.photoCams.last.isOpen,
          isTrue,
          reason: 'camera opened again for a new photo',
        );
        await _takeAndSend(tester);
        expect(
          find.byKey(const Key('photoOutcome_NOT_A_PRODUCT')),
          findsOneWidget,
        );
        expect(
          rig.server.aiRequestIds.toSet(),
          hasLength(2),
          reason: 'a new photo is a new request',
        );

        await tester.tap(find.byKey(const Key('photoScanInstead')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('fakeCamera')),
          findsOneWidget,
        ); // the barcode scanner
      },
    );
  });

  group('errors and retries', () {
    testWidgets(
      'AI unavailable → message and retry; the retry reuses the request id; then success',
      (tester) async {
        final rig = _Rig()..server.aiStatus = _ready;
        rig.server.aiError = (503, 'AI_UNAVAILABLE');
        await _start(tester, rig, consented: true);
        await _openPhoto(tester);
        await _takeAndSend(tester);
        expect(find.byKey(const Key('photoError')), findsOneWidget);
        expect(
          find.textContaining('server may have no internet'),
          findsOneWidget,
        );
        rig.server
          ..aiError = null
          ..aiResult = _matched();
        await tester.tap(find.byKey(const Key('photoRetry')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('photoOutcome_MATCHED')), findsOneWidget);
        expect(rig.server.aiRequestIds, hasLength(2));
        expect(rig.server.aiRequestIds[0], rig.server.aiRequestIds[1]);
      },
    );

    testWidgets(
      'network drop and a refused photo: a refused photo cannot be retried, only retaken',
      (tester) async {
        final rig = _Rig()..server.aiStatus = _ready;
        rig.server.aiDrops = 1;
        await _start(tester, rig, consented: true);
        await _openPhoto(tester);
        await _takeAndSend(tester);
        expect(
          find.textContaining('store server did not answer'),
          findsOneWidget,
        );
        expect(find.byKey(const Key('photoRetry')), findsOneWidget);

        rig.server.aiError = (422, 'AI_IMAGE_REFUSED');
        await tester.tap(find.byKey(const Key('photoRetry')));
        await tester.pumpAndSettle();
        expect(
          find.textContaining('Photograph only the product'),
          findsOneWidget,
        );
        expect(find.byKey(const Key('photoRetry')), findsNothing);
        expect(find.byKey(const Key('photoRetake')), findsOneWidget);
      },
    );

    testWidgets(
      'cancel while identifying: back to the photo, the late answer is ignored',
      (tester) async {
        final rig = _Rig()..server.aiStatus = _ready;
        final hold = Completer<void>();
        rig.server
          ..aiHold = hold.future
          ..aiResult = _matched();
        await _start(tester, rig, consented: true);
        await _openPhoto(tester);
        await tester.tap(find.byKey(const Key('photoCapture')));
        await _settleReal(tester);
        await tester.tap(find.byKey(const Key('photoUse')));
        await tester.pump();
        expect(find.text('Identifying the product…'), findsOneWidget);
        await tester.tap(find.byKey(const Key('photoCancelSending')));
        await tester.pump();
        expect(find.byKey(const Key('photoReviewImage')), findsOneWidget);
        hold.complete();
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('photoResults')), findsNothing);
        expect(find.byKey(const Key('photoReviewImage')), findsOneWidget);
      },
    );

    testWidgets(
      'camera permission denied: explained, nothing sent, barcode still available',
      (tester) async {
        final rig = _Rig()
          ..server.aiStatus = _ready
          ..cameraProblem = PhotoCameraProblem.permissionDenied;
        await _start(tester, rig, consented: true);
        await _openPhoto(tester);
        expect(find.byKey(const Key('photoCameraProblem')), findsOneWidget);
        expect(find.textContaining('Camera permission is off'), findsOneWidget);
        expect(rig.server.aiRequestIds, isEmpty);
        expect(find.text('Scan barcode instead'), findsOneWidget);
      },
    );

    testWidgets('leaving the screen releases the camera', (tester) async {
      final rig = _Rig()..server.aiStatus = _ready;
      await _start(tester, rig, consented: true);
      await _openPhoto(tester);
      expect(rig.photoCams.single.isOpen, isTrue);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(rig.photoCams.single.isOpen, isFalse);
    });
  });

  group('Arabic and small screens', () {
    testWidgets(
      '320 px Arabic: results in RTL with long names and translated explanations, no overflow',
      (tester) async {
        final rig = _Rig()..server.aiStatus = _ready;
        rig.server.aiResult = {
          'outcome': 'AMBIGUOUS',
          'recognition': {'name': 'جل استحمام', 'size': '500 ml'},
          'candidates': [
            _cand(
              7,
              'جل استحمام بخلاصة الصبار والخيار المنعش للبشرة الحساسة 500 مل',
              '2009100000505',
            ),
            _cand(
              9,
              'Shower Gel Extra Long Name For Sensitive Skin Family Pack',
              '2009100000999',
              score: 60,
              level: 'POSSIBLE',
              conflicts: ['different pack: photo 500 ml, product 6x500 ml'],
            ),
          ],
        };
        await _start(
          tester,
          rig,
          locale: const Locale('ar'),
          size: const Size(320, 640),
          consented: true,
        );
        await _openPhoto(tester);
        expect(find.text('التقاط صورة'), findsOneWidget);
        await _takeAndSend(tester);
        expect(find.text('المنتجات المقترحة'), findsOneWidget);
        expect(find.textContaining('نفس العلامة التجارية'), findsWidgets);
        expect(find.textContaining('عبوة مختلفة'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.textContaining('ليست نسبة احتمال'),
          200,
          scrollable: find.byType(Scrollable).last,
        );
        expect(find.textContaining('ليست نسبة احتمال'), findsOneWidget);
        final dir = Directionality.of(
          tester.element(find.byKey(const Key('photoResults'))),
        );
        expect(dir, TextDirection.rtl);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
