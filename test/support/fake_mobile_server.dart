import 'dart:convert';

import 'package:clixsell_pos/mobile/camera/scanner_camera.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// A fake ClixSell server for the Android companion tests: health, login, barcode lookup and the
/// phone side of /api/pos-link. Records what the phone sent.
class FakeMobileServer {
  String health = 'UP';
  bool offline = false;
  bool healthOffline = false;

  /// username → (password, role, fullName, storeName)
  final Map<String, (String, String, String, String?)> accounts = {
    'shini.cashier': (
      'Cashier-Pass-1',
      'CASHIER',
      'Lina Saleh',
      'Shini Supermarket',
    ),
    'shini.admin': (
      'Admin-Pass-1',
      'STORE_ADMIN',
      'Ahmad Odeh',
      'Shini Supermarket',
    ),
    'sysadmin': ('Sys-Pass-1', 'SYSTEM_ADMIN', 'System Administrator', null),
  };

  /// barcode → product json
  final Map<String, Map<String, dynamic>> products = {
    '4006381333931': {
      'productId': 1,
      'storeId': 1,
      'name': 'Jericho Milk 1L',
      'barcode': '4006381333931',
      'category': 'DAIRY',
      'sellingPrice': 5.5,
      'quantity': 12,
      'minStock': 2,
      'costPrice': null,
      'supplierName': 'Co',
      'createdAt': '2026-01-01T10:00:00',
      'updatedAt': '2026-01-01T10:00:00',
    },
  };

  final List<String> requests = [];
  final List<Map<String, dynamic>> transfers = [];
  int lookups = 0;
  int logouts = 0;
  int disconnects = 0;

  // link state
  bool paired = false;
  String pairError = '';
  bool desktopOnline = true;
  bool accepting = true;
  String cartId = 'cart-00000000-0000-4000-8000-000000000001';
  String linkState = 'CONNECTED';
  bool stateUnauthorized = false;

  /// What the desktop answers for each sent item: ADDED, STOCK_LIMIT, … or null = never answers.
  String? desktopOutcome = 'ADDED';

  /// Error code for POST transfers (STALE_CART, CART_BUSY, …); null = accepted.
  String? sendError;

  /// Network failures for the next POST transfers.
  int dropSends = 0;

  String? _token;

  http.Client client() => MockClient(_handle);

  http.Response _json(int status, Object body) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );

  http.Response _error(int status, String code) =>
      _json(status, {'code': code, 'message': code});

  Future<http.Response> _handle(http.Request r) async {
    final path = r.url.path;
    requests.add('${r.method} $path');
    if (offline) throw http.ClientException('Connection refused');
    if (path == '/api/health') {
      if (healthOffline) throw http.ClientException('Connection refused');
      return _json(health == 'UP' ? 200 : 503, {'status': health});
    }
    if (path == '/api/auth/login' && r.method == 'POST') {
      final b = jsonDecode(r.body) as Map<String, dynamic>;
      final a = accounts[b['username']];
      if (a == null || a.$1 != b['password']) {
        return _error(401, 'INVALID_CREDENTIALS');
      }
      _token = 'token-${b['username']}';
      return _json(200, {
        'token': _token,
        'user': {
          'userId': b['username'].hashCode.abs() % 1000,
          'username': b['username'],
          'fullName': a.$3,
          'role': a.$2,
          'active': true,
          'storeId': a.$4 == null ? null : 1,
          'storeName': a.$4,
          'createdAt': '2026-01-01T10:00:00',
        },
      });
    }
    final auth = r.headers['Authorization'];
    if (auth == null || auth != 'Bearer $_token') {
      return _error(401, 'UNAUTHORIZED');
    }
    if (path == '/api/auth/logout') {
      logouts++;
      _token = null;
      return http.Response('', 204);
    }
    if (path == '/api/products/by-barcode') {
      lookups++;
      final code = r.url.queryParameters['code'] ?? '';
      final p = products[code];
      if (p == null) return _error(404, 'PRODUCT_NOT_FOUND');
      return _json(200, {
        'scannedCode': code,
        'matchedBarcode': code,
        'matchType': 'EXACT',
        'product': p,
      });
    }
    if (path == '/api/pos-link/pair') {
      final code = (jsonDecode(r.body) as Map)['code'] as String;
      if (pairError.isNotEmpty) return _error(409, pairError);
      if (!code.startsWith('CLIXSELL-PAIR:1:')) {
        return _error(400, 'VALIDATION_FAILED');
      }
      paired = true;
      linkState = 'CONNECTED';
      return _json(200, _state());
    }
    if (path == '/api/pos-link/phone/state') {
      if (stateUnauthorized) return _error(401, 'UNAUTHORIZED');
      if (!paired) return _error(404, 'PAIRING_NOT_FOUND');
      if (linkState == 'CLOSED') return _error(409, 'LINK_CLOSED');
      return _json(200, _state());
    }
    if (path == '/api/pos-link/phone/transfers' && r.method == 'POST') {
      if (dropSends > 0) {
        dropSends--;
        throw http.ClientException('Connection reset');
      }
      if (!paired || linkState == 'CLOSED') return _error(409, 'LINK_CLOSED');
      if (sendError != null) return _error(409, sendError!);
      final b = Map<String, dynamic>.from(jsonDecode(r.body) as Map);
      final existing = transfers
          .where((t) => t['clientItemId'] == b['clientItemId'])
          .firstOrNull;
      if (existing == null) transfers.add(b);
      return _json(200, _view(b['clientItemId'] as String));
    }
    if (path.startsWith('/api/pos-link/phone/transfers/')) {
      return _json(200, _view(path.split('/').last));
    }
    if (path.startsWith('/api/pos-link/pairings/') && r.method == 'DELETE') {
      disconnects++;
      paired = false;
      return http.Response('', 204);
    }
    return _error(400, 'BAD_REQUEST');
  }

  Map<String, dynamic> _state() => {
    'pairingId': 'pairing-0000000000000001',
    'state': linkState,
    'closeReason': null,
    'desktopName': 'Lina Saleh',
    'desktopOnline': desktopOnline,
    'cartId': cartId,
    'accepting': accepting,
  };

  Map<String, dynamic> _view(String id) => {
    'clientItemId': id,
    'cartId': cartId,
    'productId': 1,
    'packageId': null,
    'quantity': 1,
    'status': desktopOutcome == null ? 'DELIVERING' : 'DONE',
    'outcome': desktopOutcome,
  };
}

/// A camera for tests: [emit] simulates a decoded code; [problem] shows the problem view.
class FakeScannerCamera implements ScannerCamera {
  FakeScannerCamera(this.mode);

  final ScanMode mode;
  CameraProblem? problem;
  void Function(ScannedCode code)? _onCode;
  int starts = 0;
  int stops = 0;
  int torch = 0;
  bool disposed = false;

  void emit(String value, [String? format]) => _onCode?.call(
    ScannedCode(
      value,
      format ?? (mode == ScanMode.pairingQr ? 'QR_CODE' : 'EAN_13'),
    ),
  );

  @override
  Widget preview({
    required void Function(ScannedCode code) onCode,
    required Widget Function(BuildContext context, CameraProblem problem)
    onProblem,
    Widget? overlay,
  }) {
    _onCode = onCode;
    return Builder(
      builder: (context) => problem != null
          ? onProblem(context, problem!)
          : Stack(
              children: [
                Container(key: const Key('fakeCamera'), color: Colors.black),
                ?overlay,
              ],
            ),
    );
  }

  @override
  Future<void> start() async => starts++;
  @override
  Future<void> stop() async => stops++;
  @override
  Future<void> toggleTorch() async => torch++;
  @override
  Future<void> dispose() async => disposed = true;
}
