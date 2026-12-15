import 'package:flutter/foundation.dart';

/// The DEMO / TEST build of the Android companion (`--dart-define=CLIXSELL_DEMO=true`, built together
/// with the Gradle property `clixsellDemo=true` that allows plain HTTP in the manifest). Debug builds
/// behave the same. A build without it accepts HTTPS server addresses only.
const bool kDemoBuildDefine = bool.fromEnvironment('CLIXSELL_DEMO');

bool get isDemoBuild => kDemoBuildDefine || kDebugMode;

/// The version shown in Settings (`--dart-define=CLIXSELL_BUILD=...`, e.g. the commit).
const String kBuildLabel = String.fromEnvironment(
  'CLIXSELL_BUILD',
  defaultValue: 'dev',
);

/// Why a server address was refused.
enum ServerAddressError { invalid, httpsRequired, httpPrivateOnly }

/// A checked, normalised server address (always ending in `/api`, no trailing slash).
class ServerAddress {
  const ServerAddress._(this.url);

  final String url;

  /// Accepts `http(s)://host[:port][/api]`. Plain HTTP only in the demo build and only to a private
  /// network address (10/8, 172.16/12, 192.168/16, the emulator's 10.0.2.2) or this device.
  static (ServerAddress?, ServerAddressError?) parse(String raw, {bool? demo}) {
    final allowHttp = demo ?? isDemoBuild;
    var text = raw.trim();
    if (text.isEmpty || text.contains(' ')) {
      return (null, ServerAddressError.invalid);
    }
    if (!text.contains('://')) text = '${allowHttp ? 'http' : 'https'}://$text';
    final Uri uri;
    try {
      uri = Uri.parse(text);
    } on FormatException {
      return (null, ServerAddressError.invalid);
    }
    if (!(uri.scheme == 'http' || uri.scheme == 'https') || uri.host.isEmpty) {
      return (null, ServerAddressError.invalid);
    }
    if (uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) {
      return (null, ServerAddressError.invalid);
    }
    var path = uri.path.replaceAll(RegExp(r'/+$'), '');
    if (path.isEmpty) path = '/api';
    if (path != '/api') return (null, ServerAddressError.invalid);
    if (uri.scheme == 'http') {
      if (!allowHttp) return (null, ServerAddressError.httpsRequired);
      if (!isPrivateHost(uri.host)) {
        return (null, ServerAddressError.httpPrivateOnly);
      }
    }
    final port = uri.hasPort ? ':${uri.port}' : '';
    return (ServerAddress._('${uri.scheme}://${uri.host}$port$path'), null);
  }

  /// Private IPv4 ranges, loopback and localhost. Host names are not private (they could resolve
  /// anywhere), so plain HTTP needs the computer's IP address.
  static bool isPrivateHost(String host) {
    if (host == 'localhost') return true;
    final m = RegExp(
      r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$',
    ).firstMatch(host);
    if (m == null) return false;
    final o = [for (var i = 1; i <= 4; i++) int.parse(m.group(i)!)];
    if (o.any((x) => x > 255)) return false;
    return o[0] == 10 ||
        o[0] == 127 ||
        (o[0] == 172 && o[1] >= 16 && o[1] <= 31) ||
        (o[0] == 192 && o[1] == 168);
  }
}
