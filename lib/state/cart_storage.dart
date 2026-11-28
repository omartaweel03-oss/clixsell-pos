import 'package:shared_preferences/shared_preferences.dart';

/// Where the unfinished POS invoice is kept between browser refreshes (Offline & Sync M1).
///
/// It holds ONLY the invoice: product ids, packages, quantities, discount, payment method, the
/// resumed invoice id and — while a checkout's outcome is not known — that checkout's request body.
/// Never a password, never a login token.
abstract class CartStorage {
  Future<String?> read();
  Future<void> write(String json);
  Future<void> clear();
}

/// The browser's local storage (SharedPreferences), one entry per store and user, so a cashier
/// never sees another cashier's or another store's invoice on a shared computer.
class SharedPreferencesCartStorage implements CartStorage {
  SharedPreferencesCartStorage({required int? storeId, required int userId})
    : key = 'clixsell.pos.cart.v1.${storeId ?? 'none'}.$userId';

  final String key;

  @override
  Future<String?> read() async => (await SharedPreferences.getInstance()).getString(key);

  @override
  Future<void> write(String json) async => (await SharedPreferences.getInstance()).setString(key, json);

  @override
  Future<void> clear() async => (await SharedPreferences.getInstance()).remove(key);
}

/// In memory (tests).
class MemoryCartStorage implements CartStorage {
  String? value;
  int writes = 0;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String json) async {
    value = json;
    writes++;
  }

  @override
  Future<void> clear() async => value = null;
}
