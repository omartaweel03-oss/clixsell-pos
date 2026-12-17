import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../services/product_request_client.dart';

/// The ONE unsent product request of the signed-in cashier, kept on the phone so a network loss, a closed app
/// or an expired session never loses it. Text only: the photo is never written to the phone's storage.
/// Removed when the server confirmed the request, when the cashier discards it, and at sign-out.
class RequestDraftStore {
  RequestDraftStore(this.userId, {Future<SharedPreferences> Function()? prefs})
    : _prefs = prefs ?? SharedPreferences.getInstance;

  final int userId;
  final Future<SharedPreferences> Function() _prefs;

  static const prefix = 'clixsell.mobile.productRequestDraft.';

  String get _key => '$prefix$userId';

  Future<ProductRequestDraft?> load() async {
    try {
      final raw = (await _prefs()).getString(_key);
      if (raw == null) return null;
      final j = jsonDecode(raw);
      return j is Map<String, dynamic> ? ProductRequestDraft.fromJson(j) : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> save(ProductRequestDraft d) async =>
      (await _prefs()).setString(_key, jsonEncode(d.toJson()));

  Future<void> clear() async => (await _prefs()).remove(_key);

  /// Sign-out: every user's unsent request is removed from this phone.
  static Future<void> clearAll([SharedPreferences? p]) async {
    final prefs = p ?? await SharedPreferences.getInstance();
    for (final k
        in prefs.getKeys().where((k) => k.startsWith(prefix)).toList()) {
      await prefs.remove(k);
    }
  }
}
