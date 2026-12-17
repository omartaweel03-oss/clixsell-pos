import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:clixsell_pos/l10n/ai_strings.dart';
import 'package:clixsell_pos/mobile/identify/photo_identification.dart';
import 'package:clixsell_pos/mobile/identify/product_photo.dart';
import 'package:clixsell_pos/services/api_http.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;

/// Photo preparation (privacy: no EXIF/GPS leaves the phone), the AI client and the AI text.
/// Everything is local: no camera, no network, no AI service.

Uint8List _cameraJpeg({int w = 2000, int h = 1000, int orientation = 6}) {
  final im = img.Image(width: w, height: h);
  img.fill(im, color: img.ColorRgb8(200, 120, 40));
  img.fillRect(
    im,
    x1: 0,
    y1: 0,
    x2: w ~/ 4,
    y2: h ~/ 4,
    color: img.ColorRgb8(0, 0, 255),
  );
  im.exif.imageIfd.orientation = orientation;
  im.exif.imageIfd.make = 'PhoneMaker';
  im.exif.imageIfd.model = 'Model-X';
  im.exif.gpsIfd.setGpsLocation(latitude: 32.2211, longitude: 35.2544);
  return img.encodeJpg(im, quality: 90);
}

void main() {
  group('preparePhoto', () {
    test(
      'drops EXIF incl. GPS location and camera model, bakes the orientation, shrinks to 1024 px',
      () {
        final original = _cameraJpeg();
        // the test photo really carries location data
        final before = img.decodeJpgExif(original)!;
        expect(before.gpsIfd.gpsLatitude, closeTo(32.2211, 0.001));
        expect(
          latin1.decode(original, allowInvalid: true),
          contains('PhoneMaker'),
        );

        final out = preparePhoto(original)!;
        final decoded = img.decodeJpg(out)!;
        // orientation 6 = rotate 90°: the 2000x1000 landscape sensor image becomes portrait 512x1024
        expect(decoded.width, 512);
        expect(decoded.height, 1024);
        expect(decoded.exif.isEmpty, isTrue);
        final exifAfter = img.decodeJpgExif(out);
        expect(exifAfter == null || exifAfter.isEmpty, isTrue);
        final raw = latin1.decode(out, allowInvalid: true);
        expect(raw.contains('Exif'), isFalse);
        expect(raw.contains('PhoneMaker'), isFalse);
        expect(raw.contains('Model-X'), isFalse);
        expect(out.length, lessThan(original.length));
      },
    );

    test('a small upright photo keeps its size; garbage is refused', () {
      final out = preparePhoto(_cameraJpeg(w: 400, h: 300, orientation: 1))!;
      final d = img.decodeJpg(out)!;
      expect((d.width, d.height), (400, 300));
      expect(
        preparePhoto(Uint8List.fromList(utf8.encode('not a photo'))),
        isNull,
      );
      expect(preparePhoto(Uint8List(0)), isNull);
    });
  });

  group('AI client', () {
    test(
      'status: older server → UNSUPPORTED_SERVER, unreachable → OFFLINE (never throws)',
      () async {
        final missing = ApiHttp(
          client: MockClient(
            (_) async => http.Response('{"code":"NOT_FOUND"}', 404),
          ),
          baseUrl: 'http://10.0.0.2:8080/api',
        );
        expect(
          (await AiApiClient(missing).status()).state,
          'UNSUPPORTED_SERVER',
        );
        final down = ApiHttp(
          client: MockClient(
            (_) async => throw http.ClientException('refused'),
          ),
          baseUrl: 'http://10.0.0.2:8080/api',
        );
        final s = await AiApiClient(down).status();
        expect(s.available, isFalse);
        expect(s.state, 'OFFLINE');
      },
    );

    test(
      'identify sends multipart image + clientRequestId with the session token; never more than 5',
      () async {
        late http.Request seen;
        final api = ApiHttp(
          client: MockClient((r) async {
            seen = r;
            return http.Response(
              jsonEncode({
                'requestId': 'ai-1',
                'outcome': 'AMBIGUOUS',
                'recognition': {
                  'name': 'Cola',
                  'brand': 'Cola',
                  'size': '330 ml',
                },
                'candidates': [
                  for (var i = 1; i <= 7; i++)
                    {
                      'productId': i,
                      'name': 'Cola $i',
                      'barcode': '200000000000$i',
                      'sellingPrice': 3.5,
                      'quantity': i - 1,
                      'score': 90 - i,
                      'level': 'POSSIBLE',
                      'reasons': ['same brand'],
                      'conflicts': <String>[],
                    },
                ],
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }),
          baseUrl: 'http://10.0.0.2:8080/api',
        )..token = 'tok-1';
        final r = await AiApiClient(api).identify(
          Uint8List.fromList([0xFF, 0xD8, 0xFF, 1, 2]),
          'ph-abcdefgh12',
        );
        expect(seen.url.path, '/api/ai/identify');
        expect(seen.headers['Authorization'], 'Bearer tok-1');
        expect(seen.headers['content-type'], startsWith('multipart/form-data'));
        final body = latin1.decode(seen.bodyBytes);
        expect(body, contains('name="image"'));
        expect(body, contains('ph-abcdefgh12'));
        expect(r.candidates, hasLength(PhotoIdentification.maxCandidates));
        expect(
          r.recognition.summary,
          'Cola · 330 ml',
        ); // the brand is not repeated
        expect(r.candidates.first.quantity, 0);
      },
    );

    test('request ids match what the server accepts and differ per photo', () {
      final a = newPhotoRequestId(Random(1));
      final b = newPhotoRequestId(Random(2));
      expect(RegExp(r'^[A-Za-z0-9_-]{8,64}$').hasMatch(a), isTrue);
      expect(a, isNot(b));
    });
  });

  group('AI text', () {
    testWidgets(
      'server explanations are shown in Arabic; unknown text is kept, isolated',
      (tester) async {
        late AiStrings ar;
        late AiStrings en;
        await tester.pumpWidget(
          Localizations(
            locale: const Locale('ar'),
            delegates: const [DefaultWidgetsLocalizations.delegate],
            child: Builder(
              builder: (c) {
                ar = AiStrings.of(c);
                return const SizedBox();
              },
            ),
          ),
        );
        await tester.pumpWidget(
          Localizations(
            locale: const Locale('en'),
            delegates: const [DefaultWidgetsLocalizations.delegate],
            child: Builder(
              builder: (c) {
                en = AiStrings.of(c);
                return const SizedBox();
              },
            ),
          ),
        );
        expect(ar.reason('same brand'), 'نفس العلامة التجارية');
        expect(
          ar.reason('different size: photo 1.5 l, product 330 ml'),
          startsWith('حجم مختلف'),
        );
        expect(
          ar.reason('different size: photo 1.5 l, product 330 ml'),
          contains('330 ml'),
        );
        expect(ar.reason('same size number 5'), startsWith('نفس رقم المقاس'));
        expect(ar.reason('same size number 5'), isNot(contains('number')));
        expect(
          ar.reason('size number 4 not visible in the photo: check it'),
          allOf(startsWith('رقم المقاس'), contains('4'), contains('غير ظاهر')),
        );
        expect(
          ar.reason('different size number: photo 5, product 4'),
          allOf(startsWith('رقم مقاس مختلف'), contains('photo 5')),
        );
        expect(
          ar.reason('different product type: photo gel, product powder'),
          startsWith('نوع منتج مختلف'),
        );
        expect(
          ar.reason('photo says diet, product is the regular one'),
          allOf(contains('diet'), contains('العادي')),
        );
        expect(ar.reason('something new'), '\u2068something new\u2069');
        expect(en.reason('same brand'), 'same brand');
        expect(ar.matchScore(86), contains('86'));
        expect(en.scoreNote, contains('not a probability'));
        for (final code in [
          'AI_NOT_CONFIGURED',
          'AI_KEY_REFUSED',
          'AI_UNAVAILABLE',
          'AI_TIMEOUT',
          'AI_BUSY',
          'AI_RATE_LIMITED',
          'AI_DAILY_LIMIT',
          'AI_BAD_RESPONSE',
          'AI_IMAGE_REFUSED',
          'AI_MODEL_UNAVAILABLE',
          'IMAGE_TOO_LARGE',
          'NETWORK_ERROR',
          'AI_DUPLICATE_IN_PROGRESS',
        ]) {
          expect(
            ar.error(code),
            isNot(ar.error('SOMETHING_ELSE')),
            reason: code,
          );
          expect(
            en.error(code),
            isNot(en.error('SOMETHING_ELSE')),
            reason: code,
          );
        }
      },
    );
  });
}
