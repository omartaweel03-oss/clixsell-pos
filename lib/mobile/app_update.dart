import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/api_http.dart';
import 'mobile_config.dart';

/// This APK's Android versionCode (`--dart-define=CLIXSELL_VERSION_CODE=...`, set by CI from pubspec.yaml).
/// 0 = unknown (developer build): no update notice is shown.
const int kVersionCode = int.fromEnvironment('CLIXSELL_VERSION_CODE');

/// The Android application id of this build (the DEMO build has its own id).
String get expectedApplicationId => isDemoBuild
    ? 'com.clixsell.clixsell_pos.demo'
    : 'com.clixsell.clixsell_pos';

/// A newer companion APK that the store server offers (GET /api/mobile/app-update).
class MobileAppUpdate {
  const MobileAppUpdate({
    required this.versionName,
    required this.versionCode,
    required this.sha256,
    required this.size,
    required this.downloadUri,
  });

  final String versionName;
  final int versionCode;
  final String sha256;
  final int size;
  final Uri downloadUri;
}

/// Decides from the server's answer whether to offer an update: only a valid answer for the SAME application id
/// with a HIGHER versionCode, and a download address on the same server. Anything else: no offer.
MobileAppUpdate? decideAppUpdate(
  Object? json, {
  required String serverUrl,
  required int myVersionCode,
  required String myApplicationId,
}) {
  if (myVersionCode <= 0 || json is! Map) return null;
  if (json['available'] != true) return null;
  final appId = json['applicationId'];
  final name = json['versionName'];
  final code = json['versionCode'];
  final sha = json['sha256'];
  final size = json['size'];
  final path = json['downloadPath'];
  if (appId != myApplicationId ||
      name is! String ||
      code is! int ||
      sha is! String ||
      size is! int ||
      path is! String ||
      !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha) ||
      !path.startsWith('/api/mobile/app-update/apk')) {
    return null;
  }
  if (code <= myVersionCode) return null;
  final base = Uri.tryParse(serverUrl);
  if (base == null || !(base.scheme == 'http' || base.scheme == 'https')) {
    return null;
  }
  final uri = base.replace(path: path, query: null, fragment: null);
  return MobileAppUpdate(
    versionName: name,
    versionCode: code,
    sha256: sha,
    size: size,
    downloadUri: uri,
  );
}

abstract class MobileUpdateApi {
  Future<Object?> fetch();
}

class MobileUpdateApiClient implements MobileUpdateApi {
  const MobileUpdateApiClient(this.http);
  final ApiHttp http;

  @override
  Future<Object?> fetch() => http.get('/mobile/app-update');
}

/// Opens the APK download in the phone's browser. Android then shows its normal installer, which asks the user
/// to confirm, and itself refuses an APK signed with another key or with a lower version. The app never installs
/// anything and needs no extra permission for this.
typedef UpdateLauncher = Future<bool> Function(Uri uri);

Future<bool> openInBrowser(Uri uri) async {
  try {
    return await launchUrl(uri, mode: LaunchMode.externalApplication);
  } catch (_) {
    return false;
  }
}

class MobileUpdateStrings {
  const MobileUpdateStrings(this.ar);
  final bool ar;
  static MobileUpdateStrings of(BuildContext context) =>
      MobileUpdateStrings(Localizations.localeOf(context).languageCode == 'ar');

  String available(String v) => ar
      ? 'إصدار جديد من التطبيق متاح: $v'
      : 'A new app version is available: $v';
  String get explain => ar
      ? 'التنزيل من خادم المتجر. سيطلب Android تأكيدك قبل التثبيت، وتبقى إعداداتك.'
      : 'Downloads from the store server. Android asks you to confirm the installation; your settings stay.';
  String get download => ar ? 'تنزيل' : 'Download';
  String get failed =>
      ar ? 'تعذر فتح رابط التنزيل.' : 'Could not open the download link.';
}

/// The notice on the home screen. Shows nothing until the server offers a newer APK.
class AppUpdateBanner extends StatefulWidget {
  const AppUpdateBanner({
    super.key,
    required this.api,
    required this.serverUrl,
    this.myVersionCode = kVersionCode,
    String? myApplicationId,
    this.launcher = openInBrowser,
  }) : myApplicationId = myApplicationId ?? '';

  final MobileUpdateApi api;
  final String serverUrl;
  final int myVersionCode;
  final String myApplicationId;
  final UpdateLauncher launcher;

  @override
  State<AppUpdateBanner> createState() => _AppUpdateBannerState();
}

class _AppUpdateBannerState extends State<AppUpdateBanner> {
  MobileAppUpdate? _update;

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    if (widget.myVersionCode <= 0) return;
    Object? json;
    try {
      json = await widget.api.fetch();
    } catch (_) {
      return; // older server without this endpoint, offline, ...: no notice
    }
    final u = decideAppUpdate(
      json,
      serverUrl: widget.serverUrl,
      myVersionCode: widget.myVersionCode,
      myApplicationId: widget.myApplicationId.isEmpty
          ? expectedApplicationId
          : widget.myApplicationId,
    );
    if (mounted && u != null) setState(() => _update = u);
  }

  @override
  Widget build(BuildContext context) {
    final u = _update;
    if (u == null) return const SizedBox.shrink();
    final t = MobileUpdateStrings.of(context);
    return Card(
      key: const Key('appUpdateBanner'),
      child: ListTile(
        leading: const Icon(Icons.system_update_rounded),
        title: Text(t.available('${u.versionName} (${u.versionCode})')),
        subtitle: Text(t.explain),
        trailing: FilledButton(
          key: const Key('appUpdateDownload'),
          onPressed: () async {
            final ok = await widget.launcher(u.downloadUri);
            if (!ok && context.mounted) {
              ScaffoldMessenger.maybeOf(
                context,
              )?.showSnackBar(SnackBar(content: Text(t.failed)));
            }
          },
          child: Text(t.download),
        ),
      ),
    );
  }
}
