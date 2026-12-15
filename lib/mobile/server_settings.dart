import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// The phone's saved server address. Not a secret (no password or token is ever stored by the app:
/// the login token lives in memory only, so restarting the app means signing in again).
class MobileServerStore {
  static const _key = 'clixsell.mobile.serverUrl';

  Future<String?> load() async {
    final p = await SharedPreferences.getInstance();
    return p.getString(_key);
  }

  Future<void> save(String url) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_key, url);
  }

  Future<void> clear() async {
    final p = await SharedPreferences.getInstance();
    await p.remove(_key);
  }
}

/// What a server address answered.
enum ServerProbe { ready, starting, unreachable, notClixSell }

/// GET {url}/health without a login: {"status":"UP"} = ready, {"status":"STARTING"} (503) = the server
/// is still starting (the desktop's readiness rule), anything else = not a ClixSell server.
Future<ServerProbe> probeServer(
  http.Client client,
  String url, {
  Duration timeout = const Duration(seconds: 6),
}) async {
  final http.Response r;
  try {
    r = await client.get(Uri.parse('$url/health')).timeout(timeout);
  } on TimeoutException {
    return ServerProbe.unreachable;
  } on http.ClientException {
    return ServerProbe.unreachable;
  } catch (_) {
    // SocketException / HandshakeException (dart:io, not imported on web builds)
    return ServerProbe.unreachable;
  }
  Object? body;
  try {
    body = jsonDecode(utf8.decode(r.bodyBytes));
  } catch (_) {
    return ServerProbe.notClixSell;
  }
  final status = body is Map ? body['status'] : null;
  if (r.statusCode == 200 && status == 'UP') return ServerProbe.ready;
  if (r.statusCode == 503 && (status == 'STARTING' || status == 'DOWN')) {
    return ServerProbe.starting;
  }
  return ServerProbe.notClixSell;
}
