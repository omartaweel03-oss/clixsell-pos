import 'dart:convert';
import 'dart:typed_data';

import 'package:clixsell_pos/mobile/camera/scanner_camera.dart';
import 'package:clixsell_pos/mobile/identify/product_photo.dart';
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

  // photo identification (/api/ai): the server's answers, scripted by the tests
  Map<String, dynamic> aiStatus = {
    'available': false,
    'state': 'NOT_CONFIGURED',
    'model': null,
    'maxImageBytes': 2000000,
  };

  /// true = an older server without /api/ai (404).
  bool aiMissing = false;

  /// The identify answer (outcome, recognition, candidates); null = use [aiError].
  Map<String, dynamic>? aiResult;

  /// (status, code) of a refused identify.
  (int, String)? aiError;

  /// Network failures for the next identify calls.
  int aiDrops = 0;

  /// When set, identify answers only after this completes (a slow AI).
  Future<void>? aiHold;

  /// clientRequestId of every identify that reached the server, and the bytes received.
  final List<String> aiRequestIds = [];

  // product requests (/api/product-requests, V11): false = an older server without them (404)
  bool requestsSupported = false;
  bool requestsEnabled = true;

  /// Stored requests (json as the server answers), and every submit that reached the server.
  final List<Map<String, dynamic>> productRequests = [];
  final List<Map<String, String>> requestSubmits = [];
  final List<bool> requestSubmitHadImage = [];

  /// Next submit: commit, then drop the connection (the phone never gets the answer).
  int requestDropAfterCommit = 0;

  /// Next submit: dropped before reaching the server.
  int requestDropBefore = 0;

  /// (status, code) of the next refused submit / cancel.
  (int, String)? requestError;
  final List<int> aiImageSizes = [];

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
    if (path == '/api/ai/status') {
      if (aiMissing) return _error(404, 'NOT_FOUND');
      return _json(200, aiStatus);
    }
    if (path == '/api/ai/identify' && r.method == 'POST') {
      if (aiMissing) return _error(404, 'NOT_FOUND');
      if (aiDrops > 0) {
        aiDrops--;
        throw http.ClientException('Connection reset');
      }
      final body = latin1.decode(r.bodyBytes);
      if (!(r.headers['content-type'] ?? '').startsWith(
            'multipart/form-data',
          ) ||
          !body.contains('name="image"')) {
        return _error(400, 'IMAGE_MISSING');
      }
      final id = RegExp(
        r'name="clientRequestId"\r\n\r\n([^\r]*)',
      ).firstMatch(body)?.group(1);
      aiRequestIds.add(id ?? '');
      aiImageSizes.add(r.bodyBytes.length);
      final hold = aiHold;
      if (hold != null) await hold;
      final e = aiError;
      if (e != null) return _error(e.$1, e.$2);
      return _json(200, {
        'requestId': 'ai-0001',
        'model': 'test-double',
        'elapsedMs': 5,
        ...?aiResult,
      });
    }
    if (path.startsWith('/api/product-requests')) {
      if (!requestsSupported) return _error(404, 'NOT_FOUND');
      return _productRequest(r, path);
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

  http.Response _productRequest(http.Request r, String path) {
    if (path == '/api/product-requests/status') {
      return _json(200, {
        'enabled': requestsEnabled,
        'canReview': false,
        'maxImageBytes': 1572864,
      });
    }
    if (path == '/api/product-requests' && r.method == 'POST') {
      if (requestDropBefore > 0) {
        requestDropBefore--;
        throw http.ClientException('Connection reset');
      }
      final body = latin1.decode(r.bodyBytes);
      final fields = <String, String>{
        for (final m in RegExp(
          r'name="([A-Za-z]+)"\r\n\r\n([^\r]*)',
        ).allMatches(body))
          m.group(1)!: utf8.decode(latin1.encode(m.group(2)!)),
      };
      requestSubmits.add(fields);
      requestSubmitHadImage.add(body.contains('name="image"'));
      final e = requestError;
      if (e != null) {
        requestError = null;
        return _error(e.$1, e.$2);
      }
      final existing = productRequests
          .where((p) => p['clientRequestId'] == fields['clientRequestId'])
          .toList();
      if (existing.isNotEmpty) {
        return _json(200, {'request': existing.first, 'replayed': true});
      }
      final req = <String, dynamic>{
        'requestId': productRequests.length + 1,
        'clientRequestId': fields['clientRequestId'],
        'status': 'PENDING',
        'version': 0,
        'source': fields['source'],
        'suggestedName': fields['name'],
        'barcode': fields['barcode'],
        'hasImage': body.contains('name="image"'),
        'requestedBy': 7,
        'requestedByName': 'Lina Saleh',
        'createdAt': '2026-12-17T08:00:00',
      };
      productRequests.add(req);
      if (requestDropAfterCommit > 0) {
        requestDropAfterCommit--;
        throw http.ClientException('Connection reset after commit');
      }
      return _json(201, {'request': req, 'replayed': false});
    }
    if (path == '/api/product-requests/mine') {
      final items = productRequests.reversed.toList();
      return _json(200, {
        'items': items,
        'page': 0,
        'size': 50,
        'total': items.length,
      });
    }
    if (path == '/api/product-requests/pending-count') {
      return _json(200, {
        'pending': productRequests
            .where((p) => p['status'] == 'PENDING')
            .length,
        'enabled': requestsEnabled,
      });
    }
    final m = RegExp(
      r'^/api/product-requests/(\d+)(/cancel)?$',
    ).firstMatch(path);
    if (m != null) {
      final id = int.parse(m.group(1)!);
      final req = productRequests
          .where((p) => p['requestId'] == id)
          .firstOrNull;
      if (req == null) return _error(404, 'PRODUCT_REQUEST_NOT_FOUND');
      if (m.group(2) != null && r.method == 'POST') {
        final e = requestError;
        if (e != null) {
          requestError = null;
          return _error(e.$1, e.$2);
        }
        if (req['status'] != 'PENDING') {
          return _error(409, 'PRODUCT_REQUEST_ALREADY_DECIDED');
        }
        req['status'] = 'CANCELED';
        req['version'] = (req['version'] as int) + 1;
        return _json(200, req);
      }
      return _json(200, {
        'request': req,
        'events': [
          {
            'action': 'SUBMITTED',
            'actorId': 7,
            'actorName': 'Lina Saleh',
            'createdAt': '2026-12-17T08:00:00',
          },
          if (req['status'] != 'PENDING')
            {
              'action': req['status'],
              'actorId': 3,
              'actorName': 'Ahmad Odeh',
              'createdAt': '2026-12-17T09:00:00',
            },
        ],
        'product': req['product'],
        'productStillExists': req['product'] != null,
        'similarProducts': const [],
        'sameBarcodeProducts': const [],
      });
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

/// A photo camera for tests: [problem] makes [open] fail; [capture] returns [photo].
class FakePhotoCamera implements PhotoCamera {
  PhotoCameraProblem? problem;
  Uint8List photo = Uint8List.fromList(List.filled(64, 7));
  int opens = 0;
  int captures = 0;
  int disposes = 0;
  bool isOpen = false;

  @override
  Future<void> open() async {
    opens++;
    if (problem != null) throw PhotoCameraException(problem!);
    isOpen = true;
  }

  @override
  Widget preview() =>
      Container(key: const Key('fakePhotoCamera'), color: Colors.black);

  @override
  Future<Uint8List> capture() async {
    captures++;
    return photo;
  }

  @override
  Future<void> dispose() async {
    disposes++;
    isOpen = false;
  }
}
