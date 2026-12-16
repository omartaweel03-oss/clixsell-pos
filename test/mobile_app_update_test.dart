import 'package:clixsell_pos/mobile/app_update.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

const _sha = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _demo = 'com.clixsell.clixsell_pos.demo';

Map<String, Object?> _offer({
  int code = 3,
  String appId = _demo,
  String path = '/api/mobile/app-update/apk',
  bool available = true,
  String sha = _sha,
}) => {
  'available': available,
  'applicationId': appId,
  'versionName': '1.0.2-demo',
  'versionCode': code,
  'sha256': sha,
  'size': 35000000,
  'downloadPath': path,
};

MobileAppUpdate? _decide(
  Object? json, {
  int mine = 2,
  String server = 'http://192.168.1.20:8080/api',
}) => decideAppUpdate(
  json,
  serverUrl: server,
  myVersionCode: mine,
  myApplicationId: _demo,
);

class _FakeApi implements MobileUpdateApi {
  _FakeApi(this.answer, {this.fail = false});
  final Object? answer;
  final bool fail;
  int calls = 0;
  @override
  Future<Object?> fetch() async {
    calls++;
    if (fail) throw Exception('offline');
    return answer;
  }
}

void main() {
  group('decideAppUpdate', () {
    test(
      'newer versionCode for the same app: offered, download on the same server',
      () {
        final u = _decide(_offer());
        expect(u, isNotNull);
        expect(u!.versionCode, 3);
        expect(
          u.downloadUri.toString(),
          'http://192.168.1.20:8080/api/mobile/app-update/apk',
        );
      },
    );
    test('same or lower versionCode: no offer (no downgrade suggestion)', () {
      expect(_decide(_offer(code: 2)), isNull);
      expect(_decide(_offer(code: 1)), isNull);
    });
    test('another application id (production vs DEMO): no offer', () {
      expect(_decide(_offer(appId: 'com.clixsell.clixsell_pos')), isNull);
    });
    test('unknown own version (developer build): no offer', () {
      expect(_decide(_offer(), mine: 0), isNull);
    });
    test('server says not available / malformed answers: no offer', () {
      expect(_decide(_offer(available: false)), isNull);
      expect(_decide({'available': true}), isNull);
      expect(_decide('nonsense'), isNull);
      expect(_decide(null), isNull);
      expect(_decide(_offer(sha: 'XYZ')), isNull);
      expect(_decide({..._offer(), 'versionCode': '3'}), isNull);
    });
    test(
      'download path must be the server APK endpoint (no foreign links)',
      () {
        expect(_decide(_offer(path: 'https://evil.example/x.apk')), isNull);
        expect(_decide(_offer(path: '/r/abc')), isNull);
        expect(_decide(_offer(path: '/api/mobile/app-update/apk/../../r/x')), isNull);
        expect(_decide(_offer(path: '/api/mobile/app-update/apkX')), isNull);
      },
    );
    test(
      'the download always goes to the configured server, never to another host',
      () {
        final u = _decide(
          _offer(path: '/api/mobile/app-update/apk'),
          server: 'https://store.local/api',
        );
        expect(u!.downloadUri.host, 'store.local');
        expect(u.downloadUri.scheme, 'https');
      },
    );
  });

  group('AppUpdateBanner', () {
    Future<void> pump(
      WidgetTester tester,
      Widget w, {
      Locale locale = const Locale('en'),
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          locale: locale,
          supportedLocales: const [Locale('en'), Locale('ar')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: Scaffold(body: w),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets(
      'shows the notice and opens the download only when the user taps',
      (tester) async {
        Uri? opened;
        await pump(
          tester,
          AppUpdateBanner(
            api: _FakeApi(_offer()),
            serverUrl: 'http://192.168.1.20:8080/api',
            myVersionCode: 2,
            myApplicationId: _demo,
            launcher: (u) async {
              opened = u;
              return true;
            },
          ),
        );
        expect(find.byKey(const Key('appUpdateBanner')), findsOneWidget);
        expect(find.textContaining('1.0.2-demo (3)'), findsOneWidget);
        expect(
          opened,
          isNull,
          reason: 'nothing is downloaded or installed without a tap',
        );
        await tester.tap(find.byKey(const Key('appUpdateDownload')));
        await tester.pumpAndSettle();
        expect(
          opened.toString(),
          'http://192.168.1.20:8080/api/mobile/app-update/apk',
        );
      },
    );

    testWidgets(
      'nothing shown when up to date, offline, or the own version is unknown',
      (tester) async {
        await pump(
          tester,
          AppUpdateBanner(
            api: _FakeApi(_offer(code: 2)),
            serverUrl: 'http://10.0.0.2:8080/api',
            myVersionCode: 2,
            myApplicationId: _demo,
          ),
        );
        expect(find.byKey(const Key('appUpdateBanner')), findsNothing);
        await pump(
          tester,
          AppUpdateBanner(
            api: _FakeApi(null, fail: true),
            serverUrl: 'http://10.0.0.2:8080/api',
            myVersionCode: 2,
            myApplicationId: _demo,
          ),
        );
        expect(find.byKey(const Key('appUpdateBanner')), findsNothing);
        final api = _FakeApi(_offer());
        await pump(
          tester,
          AppUpdateBanner(
            api: api,
            serverUrl: 'http://10.0.0.2:8080/api',
            myVersionCode: 0,
            myApplicationId: _demo,
          ),
        );
        expect(find.byKey(const Key('appUpdateBanner')), findsNothing);
        expect(api.calls, 0);
      },
    );

    testWidgets('Arabic text', (tester) async {
      await pump(
        tester,
        AppUpdateBanner(
          api: _FakeApi(_offer()),
          serverUrl: 'http://10.0.0.2:8080/api',
          myVersionCode: 2,
          myApplicationId: _demo,
          launcher: (_) async => false,
        ),
        locale: const Locale('ar'),
      );
      expect(find.textContaining('إصدار جديد'), findsOneWidget);
      await tester.tap(find.byKey(const Key('appUpdateDownload')));
      await tester.pumpAndSettle();
      expect(find.text('تعذر فتح رابط التنزيل.'), findsOneWidget);
    });
  });
}
