import 'dart:convert';

import 'package:clixsell_pos/services/api_http.dart';
import 'package:clixsell_pos/services/product_api_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// An in-memory imitation of the ClixSell Spring Boot API, used by the
/// Flutter tests. It answers the same URLs with the same JSON shapes and
/// error codes as the real backend, including login tokens, the role rules
/// (401 / 403) and per-store data isolation.
///
/// Starts with:
/// * `sysadmin` / `Admin-Pass-1` (System Admin)
/// * store 1 "Shini Supermarket" with `shini.admin` / `Admin-Pass-1` and
///   `shini.cashier` / `Cashier-Pass-1`
class FakeProductBackend {
  FakeProductBackend() {
    addUser(
      'sysadmin',
      'Admin-Pass-1',
      'SYSTEM_ADMIN',
      null,
      fullName: 'System Administrator',
    );
    final shini = addStore('Shini Supermarket', address: 'Ramallah');
    addUser(
      'shini.admin',
      'Admin-Pass-1',
      'STORE_ADMIN',
      shini,
      fullName: 'Shini Manager',
    );
    addUser(
      'shini.cashier',
      'Cashier-Pass-1',
      'CASHIER',
      shini,
      fullName: 'Ahmad Saleh',
    );
  }

  static const String baseUrl = 'http://fake-server/api';

  /// "Database rows", in ProductResponse JSON format (with storeId).
  final List<Map<String, dynamic>> rows = [];

  /// Supplier names (lower case) the real backend would refuse for a new link (D16).
  final Set<String> inactiveSuppliers = {};
  final List<Map<String, dynamic>> stores = [];
  final List<Map<String, dynamic>> users = [];

  /// Sales ("sales" + their lines), in SaleResponse JSON format.
  final List<Map<String, dynamic>> sales = [];

  /// Every cash amount received sent with a completed sale.
  final List<double> cashReceivedLog = [];

  /// Store upgrade: the store's cash rounding step (agorot) and the POS favorites (product ids).
  int cashRoundingMinor = 0;
  List<int> favoriteIds = [];
  final List<Map<String, dynamic>> returns = [];

  /// Approved cash refund policy: when set, a return is refused as the real backend does when the
  /// drawer lacks cash (409 DRAWER_INSUFFICIENT with the two amounts).
  ({String available, String required})? refuseCashRefund;

  /// Every requestKey sent with POST /api/returns (null when none).
  final List<String?> returnRequestKeys = [];

  /// saleItemId → purchase cost copied when the sale was completed (server side only).
  final Map<int, double?> unitCosts = {};
  int _nextSaleId = 1;
  int _nextSaleItemId = 1;
  final Map<int, int> _invoiceCounter = {}; // storeId → next number
  final Map<String, String> _passwords = {}; // username → password
  final Map<String, int> _sessions = {}; // token → userId

  /// Every request received, e.g. "POST /api/products".
  final List<String> requests = [];

  /// The body of the last PUT /api/store/settings (to check what was sent).
  Map<String, dynamic>? lastStoreSettingsBody;

  /// Database backups made through Settings → Backup (newest first).
  final List<Map<String, dynamic>> backups = [];

  /// Like the real server: true in the demo profile (the default here, as in the
  /// E2E runs), where published demo passwords are allowed and not flagged.
  /// Set to false to behave like a real installation.
  bool demoProfile = true;

  /// The published demo passwords (compared ignoring case, like the server).
  static const publicDemoPasswords = {
    'admin12345',
    'admin-pass-1',
    'admin-pass-2',
    'cashier-pass-1',
  };
  static const demoPasswordMessage =
      'This is a publicly documented demo password. Choose your own password.';
  bool _isDemo(String p) =>
      !demoProfile && publicDemoPasswords.contains(p.toLowerCase());

  /// The password a user would log in with now (to check password changes).
  String? passwordOf(String username) => _passwords[username];

  /// How many logins (sessions) a user has open.
  int sessionsOf(String username) {
    final id = userByName(username)?['userId'];
    return _sessions.values.where((v) => v == id).length;
  }

  /// Date/time given to completed sales and returns (change it to build a history).
  String saleTime = '2026-11-04T10:05:00';

  /// When true the reports API answers 500 (to test the error state).
  bool failReports = false;

  // ── V10 foreign cash (as the real server: /api/fx/**, /api/reports/fx, cashCurrency at checkout) ──
  /// Today's rates answer (GET /api/fx/rates); default: no foreign currency.
  Map<String, dynamic> fxRates = {'businessDate': '2026-11-29', 'ilsChangeUnitMinor': 10, 'rates': <Object>[]};
  final Map<String, Map<String, dynamic>> fxPolicies = {
    for (final c in ['USD', 'EUR', 'JOD'])
      c: {
        'currency': c,
        'acceptCash': false,
        'mode': 'PUBLISHED_MINUS_MARGIN',
        'marginBps': 0,
        'maxRateAgeDays': 4,
        'allowCachedOffline': true,
        'maxManualDeviationBps': 500,
        'version': -1,
      },
  };
  List<Map<String, dynamic>> fxReportLines = [];
  final List<String> fxRequests = [];
  int _nextRateId = 100;
  Map<String, dynamic>? _fxQuote;

  /// A manual rate as the server answers it (also makes it today's rate).
  Map<String, dynamic> setFxRate(String currency, String rate, {int? id}) {
    final parts = rate.split('.');
    final frac = (parts.length > 1 ? parts[1] : '').padRight(6, '0');
    final r = {
      'currency': currency,
      'available': true,
      'appliedRateId': id ?? _nextRateId++,
      'rate': rate,
      'ppm': int.parse(parts[0]) * 1000000 + int.parse(frac),
      'basis': 'MANUAL',
      'businessDate': '2026-11-29',
      'sourceText': 'MANUAL by test',
      'approvedBy': 'shini.admin',
    };
    final list = [for (final x in fxRates['rates'] as List) if ((x as Map)['currency'] != currency) x, r];
    fxRates = {...fxRates, 'rates': list};
    fxPolicies[currency] = {...fxPolicies[currency]!, 'acceptCash': true, 'mode': 'MANUAL_DAILY'};
    return r;
  }

  http.Response _fx(String role, String path, String method, Map<String, dynamic> Function() body) {
    fxRequests.add('$method $path');
    if (path == '/api/fx/rates' && method == 'GET') return _json(200, fxRates);
    if (role != 'STORE_ADMIN') return _forbidden();
    if (path == '/api/fx/policies' && method == 'GET') return _json(200, fxPolicies.values.toList());
    if (path.startsWith('/api/fx/policies/') && method == 'PUT') {
      final c = path.split('/').last;
      final old = fxPolicies[c]!;
      fxPolicies[c] = {...old, ...body(), 'currency': c, 'version': (old['version'] as int) + 1}..remove('expectedVersion');
      return _json(200, fxPolicies[c]!);
    }
    if (path == '/api/fx/settings') {
      if (method == 'PUT') fxRates = {...fxRates, 'ilsChangeUnitMinor': body()['ilsChangeUnitMinor']};
      return _json(200, {'businessTimezone': 'Asia/Hebron', 'ilsChangeUnitMinor': fxRates['ilsChangeUnitMinor'], 'version': 0,
          'businessDate': '2026-11-29'});
    }
    if (path == '/api/fx/rates/manual' && method == 'POST') {
      final b = body();
      if (b['confirmDeviation'] != true && b['rate'] == '9.99') {
        return _error(409, 'RATE_DEVIATION_CONFIRM', 'The rate differs from the latest published reference 3.70 by 17000 basis points');
      }
      return _json(200, setFxRate(b['currency'] as String, b['rate'] as String));
    }
    if (path.startsWith('/api/fx/rates/') && path.endsWith('/withdraw')) {
      final id = int.parse(path.split('/')[4]);
      fxRates = {...fxRates, 'rates': [for (final x in fxRates['rates'] as List) if ((x as Map)['appliedRateId'] != id) x]};
      return _json(200, {'withdrawn': id});
    }
    if (path == '/api/fx/history') return _json(200, {'applied': <Object>[], 'published': <Object>[], 'audit': <Object>[]});
    return _error(404, 'NOT_FOUND', 'Unknown FX path');
  }

  /// Delay of the reports API answers (to see the loading state).
  Duration? reportsDelay;

  /// When true, every request fails as if the server were not running.
  bool offline = false;

  /// M5.1: manual stock changes received with PUT /api/products/{id} (with the optional stockReason).
  final List<Map<String, dynamic>> stockAdjustments = [];

  // ── Offline & Sync M1 ──
  /// The next N checkouts (POST /api/sales) fail on the network BEFORE reaching the server.
  int dropSalesBeforeServer = 0;

  /// The next N checkouts are COMPLETED by the server, then the answer is lost (network error).
  int loseSaleResponses = 0;

  /// GET /api/health answers DOWN (503) when false.
  bool healthy = true;

  /// Every checkout body received by the server (in order).
  final List<Map<String, dynamic>> checkoutBodies = [];

  /// When true, only the product list fails (as if that call broke).
  bool productsUnavailable = false;

  int _nextProductId = 1;
  int _nextStoreId = 1;
  int _nextUserId = 1;
  int _nextToken = 1;

  late final http.Client client = MockClient(_handle);

  // ── Guardian Mode (the real rules are tested in the backend) ───────────

  /// storeId → Guardian Mode on (every store starts OFF, like the backend).
  final Map<int, bool> guardianOn = {};

  /// storeId → the dashboard JSON the backend would send while ON.
  final Map<int, Map<String, dynamic>> guardianDashboards = {};

  /// storeId → activity log rows (newest first), as /api/guardian/activity.
  final Map<int, List<Map<String, dynamic>>> guardianLog = {};

  /// Query of the last /api/guardian/dashboard call.
  Map<String, String>? lastGuardianQuery;

  Future<http.Response> _guardian(
    Map<String, dynamic> user,
    int storeId,
    String path,
    String method,
    Map<String, dynamic> Function() body,
    Map<String, String> query,
  ) async {
    final log = guardianLog.putIfAbsent(storeId, () => []);
    Map<String, dynamic> status() {
      final last = log.where(
        (e) =>
            e['type'] == 'GUARDIAN_ENABLED' || e['type'] == 'GUARDIAN_DISABLED',
      );
      return {
        'enabled': guardianOn[storeId] ?? false,
        'changedAt': last.isEmpty ? null : last.first['createdAt'],
        'changedBy': last.isEmpty ? null : last.first['userName'],
        'activityTrackedSince': '2026-11-01T09:00:00',
      };
    }

    if (path == '/api/guardian/status' && method == 'GET') {
      return _json(200, status());
    }
    if (path == '/api/guardian/status' && method == 'PUT') {
      final on = body()['enabled'];
      if (on is! bool) {
        return _error(400, 'VALIDATION_FAILED', 'Send true or false');
      }
      if ((guardianOn[storeId] ?? false) != on) {
        guardianOn[storeId] = on;
        log.insert(0, {
          'logId': log.length + 1,
          'type': on ? 'GUARDIAN_ENABLED' : 'GUARDIAN_DISABLED',
          'createdAt': saleTime,
          'userId': user['userId'],
          'userName': user['fullName'],
          'entityName': _find(stores, 'storeId', storeId)!['name'],
          'details': <String, dynamic>{},
        });
      }
      return _json(200, status());
    }
    final on = guardianOn[storeId] ?? false;
    if (path == '/api/guardian/dashboard') {
      lastGuardianQuery = query;
      if (!on) return _json(200, {'enabled': false, 'status': status()});
      return _json(200, {
        ...(guardianDashboards[storeId] ?? const {}),
        'enabled': true,
        'status': status(),
      });
    }
    if (path == '/api/guardian/alerts') {
      final d = guardianDashboards[storeId] ?? const {};
      return _json(200, {
        'enabled': on,
        'alerts': on ? (d['allAlerts'] ?? d['topAlerts'] ?? []) : [],
      });
    }
    if (path == '/api/guardian/activity') {
      final type = query['type'];
      final rows = [
        for (final e in log)
          if (type == null || e['type'] == type) e,
      ];
      final page = int.tryParse(query['page'] ?? '0') ?? 0;
      return _json(200, {
        'enabled': on,
        'page': page,
        'pageSize': 50,
        'total': on ? rows.length : 0,
        'trackedSince': '2026-11-01T09:00:00',
        'entries': on ? rows.skip(page * 50).take(50).toList() : [],
      });
    }
    return _error(404, 'NOT_FOUND', 'Unknown Guardian path');
  }

  /// GET /api/system/update-status answer. Default: the real shape when no updater has reported yet.
  Map<String, dynamic> updateStatus = {
    'running': {
      'version': '1.0.1',
      'build': 2,
      'sourceCommit': 'abcdef1234567890abcdef1234567890abcdef12',
      'schema': 'V10',
      'versionDir': '1.0.1-abcdef1',
    },
    'installation': null,
    'updater': null,
    'requests': <String, dynamic>{'checkRequestedAt': null, 'postponedUntil': null},
  };

  /// true: the update-status request fails like a stopped server (503).
  bool updateStatusDown = false;

  /// The update requests the app made ('check', 'postpone:24', 'resume').
  final List<String> updateRequests = [];

  /// GET /api/ai/status answer (Store Admin / Cashier; the System Admin has no store → 403).
  Map<String, dynamic> aiStatus = {'available': false, 'state': 'NOT_CONFIGURED', 'model': null, 'maxImageBytes': 2000000};

  /// GET /api/sync/status answer (role, storeId → body). Default: no central server set up, 3 records waiting.
  Map<String, dynamic> Function(String role, int? storeId) syncStatus =
      (role, storeId) => {
        'configured': false,
        'synced': false,
        'events': {'pending': 3, 'sent': 0, 'acked': 0, 'quarantined': 0},
        'lastSuccessAt': null,
        'lastErrorCode': null,
        'consecutiveFailures': 0,
        'blockedAt': null,
      };

  // ── Seeding helpers ────────────────────────────────────────────────────

  int addStore(String name, {String? address, bool active = true}) {
    final id = _nextStoreId++;
    stores.add({
      'storeId': id,
      'name': name,
      'address': address,
      'phone': null,
      'status': active ? 'ACTIVE' : 'INACTIVE',
      'createdAt': '2026-11-01T09:00:00',
    });
    return id;
  }

  int addUser(
    String username,
    String password,
    String role,
    int? storeId, {
    String fullName = 'Test User',
    bool active = true,
  }) {
    final id = _nextUserId++;
    users.add({
      'userId': id,
      'username': username,
      'fullName': fullName,
      'role': role,
      'storeId': storeId,
      'status': active ? 'ACTIVE' : 'INACTIVE',
      'createdAt': '2026-11-01T09:00:00',
    });
    _passwords[username] = password;
    return id;
  }

  /// Adds a product row directly, as if it were already in the database.
  Map<String, dynamic> seed({
    required String name,
    required String barcode,
    String category = 'dairy',
    required double price,
    required int quantity,
    required int minStock,
    String supplier = 'Dairy Co',
    int storeId = 1,
    double? cost,
  }) {
    final row = _productRow(_nextProductId++, storeId, {
      'name': name,
      'barcode': barcode,
      'category': category,
      'sellingPrice': price,
      'quantity': quantity,
      'minStock': minStock,
      'supplierName': supplier,
      'costPrice': cost,
    }, createdAt: '2025-01-01T10:00:00');
    rows.add(row);
    return row;
  }

  /// Ends every login, e.g. to simulate an expired session.
  void endAllSessions() => _sessions.clear();

  /// Login tokens currently valid (Offline & Sync M1: to prove none is ever stored with the cart).
  List<String> get activeTokens => _sessions.keys.toList();

  /// A logged-in [ProductApiClient] for [username] (no UI needed).
  ProductApiClient apiClient({String as = 'shini.admin'}) {
    final token = 'token-${_nextToken++}';
    _sessions[token] = userByName(as)!['userId'] as int;
    final api = ApiHttp(client: client, baseUrl: baseUrl)..token = token;
    return ProductApiClient(api);
  }

  ApiHttp newHttp() => ApiHttp(client: client, baseUrl: baseUrl);

  Map<String, dynamic>? rowById(int id) => _find(rows, 'productId', id);
  Map<String, dynamic>? userByName(String username) {
    for (final u in users) {
      if (u['username'] == username) return u;
    }
    return null;
  }

  static Map<String, dynamic>? _find(
    List<Map<String, dynamic>> list,
    String key,
    int id,
  ) {
    for (final r in list) {
      if (r[key] == id) return r;
    }
    return null;
  }

  // ── Mobile ↔ Desktop POS link (Android companion), desktop side only ──────

  /// True once "the phone" has paired (tests flip it).
  bool posLinkConnected = false;

  /// Items "the phone" sent; delivered on every desktop poll until acknowledged (like the server).
  final List<Map<String, dynamic>> posLinkQueue = [];

  /// Every desktop poll: {cartId, accepting}.
  final List<Map<String, dynamic>> posLinkPolls = [];

  /// Every acknowledgement: {clientItemId, outcome}.
  final List<Map<String, dynamic>> posLinkAcks = [];

  /// Fail the next acknowledgements like a lost network answer.
  int dropPosLinkAcks = 0;

  /// The link state the poll reports (CLOSED to end it).
  String? posLinkStateOverride;

  http.Response _posLink(String path, String method, Map<String, dynamic> Function() body) {
    if (path == '/api/pos-link/pairings' && method == 'POST') {
      return _json(200, {
        'pairingId': 'pairing-0000000000000001',
        'qrCode': 'CLIXSELL-PAIR:1:pairing-0000000000000001:secret-00000000000001',
        'expiresAt': '2026-12-15T10:00:00Z',
        'expiresInSeconds': 120,
        'serverAddresses': ['http://192.168.1.20:8080/api'],
      });
    }
    if (path == '/api/pos-link/desktop/poll' && method == 'POST') {
      final b = body();
      posLinkPolls.add({'cartId': b['cartId'], 'accepting': b['accepting']});
      final state = posLinkStateOverride ?? (posLinkConnected ? 'CONNECTED' : 'PENDING');
      return _json(200, {
        'state': state,
        'phoneConnected': state == 'CONNECTED',
        'closeReason': state == 'CLOSED' ? 'PHONE_DISCONNECTED' : null,
        'items': state == 'CONNECTED' ? posLinkQueue : <Object>[],
      });
    }
    if (path == '/api/pos-link/desktop/ack' && method == 'POST') {
      if (dropPosLinkAcks > 0) {
        dropPosLinkAcks--;
        throw http.ClientException('Connection reset');
      }
      for (final r in (body()['results'] as List)) {
        final m = Map<String, dynamic>.from(r as Map);
        posLinkAcks.add(m);
        posLinkQueue.removeWhere((i) => i['clientItemId'] == m['clientItemId']);
      }
      return http.Response('', 204);
    }
    if (path.startsWith('/api/pos-link/pairings/') && method == 'DELETE') {
      posLinkConnected = false;
      return http.Response('', 204);
    }
    return _error(400, 'BAD_REQUEST', 'Unexpected pos-link request');
  }

  // ── Request handling ───────────────────────────────────────────────────

  Future<http.Response> _handle(http.Request request) async {
    if (offline) throw http.ClientException('Connection refused');
    final path = request.url.path; // e.g. /api/products/3
    final method = request.method;
    requests.add('$method $path');
    Map<String, dynamic> body() => request.body.isEmpty
        ? {}
        : jsonDecode(request.body) as Map<String, dynamic>;

    if (path == '/api/auth/login' && method == 'POST') return _login(body());
    if (path == '/api/health' && method == 'GET') {
      return healthy
          ? _json(200, {'status': 'UP'})
          : _json(503, {'status': 'DOWN'});
    }
    if (path == '/api/sales' && method == 'POST' && dropSalesBeforeServer > 0) {
      dropSalesBeforeServer--;
      throw http.ClientException('Connection refused');
    }

    final user = _currentUser(request);
    if (user == null) return _error(401, 'UNAUTHORIZED', 'Please log in');
    final role = user['role'] as String;
    final storeId = user['storeId'] as int?;

    if (path == '/api/auth/logout') {
      _sessions.remove(_token(request));
      return http.Response('', 204);
    }

    if (path == '/api/ai/status' && method == 'GET') {
      if (role == 'SYSTEM_ADMIN') return _forbidden();
      return _json(200, aiStatus);
    }

    // Own account security status (Settings warning): administrators only.
    if (path == '/api/auth/me/security-status' && method == 'GET') {
      if (role == 'CASHIER') return _forbidden();
      // The real server checks the stored hash; the fake knows the password.
      return _json(200, {
        'demoPasswordInUse': _isDemo(
          _passwords[user['username'] as String] ?? '',
        ),
      });
    }
    // Own password (Settings → Profile): System Admin and Store Admin only.
    if (path == '/api/auth/me/password' && method == 'PUT') {
      if (role == 'CASHIER') return _forbidden();
      return _changeOwnPassword(user, _token(request)!, body());
    }
    // Central synchronization status: administrators only; a Store Admin sees own store's records.
    if (path == '/api/sync/status' && method == 'GET') {
      if (role == 'CASHIER') return _forbidden();
      return _json(200, syncStatus(role, storeId));
    }
    // Software updates (Settings): administrators only; requests only, never sources or trust.
    if (path.startsWith('/api/system/update-status')) {
      if (role == 'CASHIER') return _forbidden();
      if (updateStatusDown) return _error(503, 'UNAVAILABLE', 'Server restarting');
      if (path == '/api/system/update-status' && method == 'GET') return _json(200, updateStatus);
      final req = <String, dynamic>{...?(updateStatus['requests'] as Map?)?.cast<String, dynamic>()};
      if (path == '/api/system/update-status/check' && method == 'POST') {
        updateRequests.add('check');
        req['checkRequestedAt'] = '2026-12-16T10:00:00Z';
        req['postponedUntil'] = null;
        updateStatus['requests'] = req;
        return _json(202, req);
      }
      if (path == '/api/system/update-status/postpone' && method == 'POST') {
        final h = body()['hours'];
        updateRequests.add('postpone:$h');
        req['postponedUntil'] = '2026-12-17T10:00:00Z';
        req['postponedBy'] = user['username'];
        updateStatus['requests'] = req;
        return _json(200, req);
      }
      if (path == '/api/system/update-status/resume' && method == 'POST') {
        updateRequests.add('resume');
        req['postponedUntil'] = null;
        updateStatus['requests'] = req;
        return _json(200, req);
      }
      return _error(404, 'NOT_FOUND', 'Unknown update path');
    }
    // Own store's settings (Settings → Taxes / General): Store Admin only.
    if (path == '/api/store/settings' && method == 'PUT') {
      if (role != 'STORE_ADMIN') return _forbidden();
      return _storeSettings(storeId!, body());
    }

    // System Admin area
    if (path.startsWith('/api/admin/')) {
      if (role != 'SYSTEM_ADMIN') return _forbidden();
      if (path == '/api/admin/security-status' && method == 'GET') {
        // The real server checks the stored hash; the fake knows the password.
        return _json(200, {
          'demoPasswordInUse': _isDemo(
            _passwords[user['username'] as String] ?? '',
          ),
        });
      }
      return _admin(path, method, body);
    }
    // Store Admin: cashiers of own store
    if (path.startsWith('/api/store/cashiers')) {
      if (role != 'STORE_ADMIN') return _forbidden();
      return _staff(
        storeId!,
        'CASHIER',
        path.substring('/api/store/cashiers'.length),
        method,
        body,
      );
    }
    // Own store settings
    if (path == '/api/store' && method == 'GET') {
      if (role == 'SYSTEM_ADMIN') return _forbidden();
      return _json(200, {
        ..._storeJson(_find(stores, 'storeId', storeId!)!),
        'cashRoundingMinor': cashRoundingMinor,
      });
    }
    if (path == '/api/favorites' && method == 'PUT') {
      // as the real server: the Store Admin saves the complete new list, in order (at most 40)
      if (role != 'STORE_ADMIN') return _forbidden();
      final ids = [for (final v in (body()['productIds'] as List? ?? const [])) (v as num).toInt()];
      if (ids.length > 40) return _error(400, 'VALIDATION_FAILED', 'At most 40 favorites');
      favoriteIds = ids;
    }
    if (path == '/api/favorites' && (method == 'GET' || method == 'PUT')) {
      if (role == 'SYSTEM_ADMIN') return _forbidden();
      return _json(200, [
        for (var i = 0; i < favoriteIds.length; i++)
          {
            'productId': favoriteIds[i],
            'name': 'p${favoriteIds[i]}',
            'position': i,
          },
      ]);
    }
    // POS: sales and returns (Store Admin and Cashier, own store)
    if (path.startsWith('/api/sales') || path.startsWith('/api/returns')) {
      if (role == 'SYSTEM_ADMIN') return _forbidden();
      return _pos(user, storeId!, path, method, body, request);
    }
    if (path.startsWith('/api/fx')) {
      if (role == 'SYSTEM_ADMIN') return _forbidden();
      return _fx(role, path, method, body);
    }
    if (path == '/api/reports/fx') {
      if (role != 'STORE_ADMIN') return _forbidden();
      return _json(200, {'currencies': fxReportLines, 'totalRevenueIls': '0.00', 'totalChangeIls': '0.00'});
    }
    // Reports & Sales Analytics: Store Admin only, own store
    if (path.startsWith('/api/reports')) {
      if (role != 'STORE_ADMIN') return _forbidden();
      if (reportsDelay != null) await Future<void>.delayed(reportsDelay!);
      if (failReports) {
        return _error(500, 'SERVER_ERROR', 'Report server error');
      }
      return _reports(storeId!, path, request.url.queryParameters);
    }
    // Guardian Mode (Figure 3.1): Store Admin only, own store.
    if (path.startsWith('/api/guardian')) {
      if (role != 'STORE_ADMIN') return _forbidden();
      return _guardian(
        user,
        storeId!,
        path,
        method,
        body,
        request.url.queryParameters,
      );
    }
    if (path.startsWith('/api/pos-link')) {
      if (role == 'SYSTEM_ADMIN') return _forbidden();
      return _posLink(path, method, body);
    }
    // Products: Store Admin (all) and Cashier (read only), own store
    if (path.startsWith('/api/products')) {
      if (role == 'SYSTEM_ADMIN') return _forbidden();
      if (role == 'CASHIER' &&
          (method != 'GET' || path.endsWith('generate-barcode'))) {
        return _forbidden();
      }
      final response = _products(storeId!, path, method, body);
      if (role != 'CASHIER') return response;
      // Cashiers never receive purchase costs (same as the backend).
      final data = jsonDecode(response.body);
      Object strip(Object? row) => {
        ...(row as Map<String, dynamic>),
        'costPrice': null,
      };
      return _json(
        response.statusCode,
        data is List ? data.map(strip).toList() : strip(data),
      );
    }
    return _error(400, 'BAD_REQUEST', 'Unexpected request');
  }

  String? _token(http.Request r) {
    final h = r.headers['Authorization'] ?? r.headers['authorization'];
    return h != null && h.startsWith('Bearer ') ? h.substring(7) : null;
  }

  Map<String, dynamic>? _currentUser(http.Request r) {
    final token = _token(r);
    final userId = token == null ? null : _sessions[token];
    if (userId == null) return null;
    final user = _find(users, 'userId', userId);
    if (user == null || user['status'] != 'ACTIVE') return null;
    final storeId = user['storeId'] as int?;
    if (storeId != null &&
        _find(stores, 'storeId', storeId)?['status'] != 'ACTIVE') {
      return null;
    }
    return user;
  }

  http.Response _login(Map<String, dynamic> body) {
    var username = (body['username'] as String? ?? '').trim().toLowerCase();
    // V9: an e-mail signs in like its username
    if (username.contains('@')) {
      final byMail = users.where((u) => u['email'] == username).firstOrNull;
      username = byMail == null ? '' : byMail['username'] as String;
    }
    final user = userByName(username);
    if (user == null || _passwords[username] != body['password']) {
      return _error(401, 'INVALID_CREDENTIALS', 'Invalid username or password');
    }
    final storeId = user['storeId'] as int?;
    if (user['status'] != 'ACTIVE' ||
        (storeId != null &&
            _find(stores, 'storeId', storeId)?['status'] != 'ACTIVE')) {
      return _error(
        401,
        'ACCOUNT_DISABLED',
        'This account or its store has been deactivated',
      );
    }
    final token = 'token-${_nextToken++}';
    _sessions[token] = user['userId'] as int;
    return _json(200, {
      'token': token,
      'expiresAt': '2026-11-02T09:00:00',
      'user': _userJson(user),
    });
  }

  Map<String, dynamic> _userJson(Map<String, dynamic> u) {
    final storeId = u['storeId'] as int?;
    return {
      ...u,
      'storeName': storeId == null
          ? null
          : _find(stores, 'storeId', storeId)?['name'],
    };
  }

  Map<String, dynamic> _storeJson(Map<String, dynamic> st) => {
    'taxRate': 16.0,
    'maxDiscountPercent': 10.0,
    ...st,
    'adminCount': users
        .where(
          (u) => u['storeId'] == st['storeId'] && u['role'] == 'STORE_ADMIN',
        )
        .length,
    'cashierCount': users
        .where((u) => u['storeId'] == st['storeId'] && u['role'] == 'CASHIER')
        .length,
  };

  http.Response _changeOwnPassword(
    Map<String, dynamic> user,
    String token,
    Map<String, dynamic> b,
  ) {
    final username = user['username'] as String;
    final current = b['currentPassword'] as String? ?? '';
    final next = b['newPassword'] as String? ?? '';
    Map<String, String>? problem;
    if (current.isEmpty) {
      problem = {'currentPassword': 'Current password is required'};
    } else if (_passwords[username] != current) {
      problem = {'currentPassword': 'Current password is incorrect'};
    } else if (next.length < 8) {
      problem = {'newPassword': 'Password must be at least 8 characters'};
    } else if (next == current) {
      problem = {
        'newPassword':
            'The new password must be different from the current one',
      };
    } else if (_isDemo(next)) {
      problem = {'newPassword': demoPasswordMessage};
    }
    if (problem != null) {
      return _error(
        400,
        'VALIDATION_FAILED',
        'Some fields are not valid',
        problem,
      );
    }
    _passwords[username] = next;
    // Every other session of this user ends; this one stays.
    _sessions.removeWhere((t, id) => id == user['userId'] && t != token);
    return http.Response('', 204);
  }

  http.Response _storeSettings(int storeId, Map<String, dynamic> b) {
    // Same rules as the backend: only the values sent change.
    lastStoreSettingsBody = Map.of(b);
    final errors = <String, String>{};
    void percent(String key, String label) {
      final v = (b[key] as num?)?.toDouble();
      if (v != null && (v < 0 || v > 100)) {
        errors[key] = '$label must be between 0 and 100';
      }
    }

    percent('taxRate', 'Tax rate');
    percent('maxDiscountPercent', 'Maximum discount');
    final address = (b['address'] as String?)?.trim();
    final phone = (b['phone'] as String?)?.trim();
    if (address != null && address.length > 120) {
      errors['address'] = 'Address must be 120 characters or fewer';
    }
    if (phone != null &&
        phone.isNotEmpty &&
        !RegExp(r'^[0-9+()\- ]{1,30}$').hasMatch(phone)) {
      errors['phone'] =
          'Phone may contain only digits, spaces, +, - and brackets';
    }
    if (errors.isNotEmpty) {
      return _error(
        400,
        'VALIDATION_FAILED',
        'Some fields are not valid',
        errors,
      );
    }
    final st = _find(stores, 'storeId', storeId)!;
    if (b['taxRate'] != null) st['taxRate'] = (b['taxRate'] as num).toDouble();
    if (b['maxDiscountPercent'] != null) {
      st['maxDiscountPercent'] = (b['maxDiscountPercent'] as num).toDouble();
    }
    if (address != null) st['address'] = address.isEmpty ? null : address;
    if (phone != null) st['phone'] = phone.isEmpty ? null : phone;
    return _json(200, _storeJson(st));
  }

  http.Response _admin(
    String path,
    String method,
    Map<String, dynamic> Function() body,
  ) {
    if (path == '/api/admin/backups' && method == 'GET') {
      return _json(200, {
        'folder': '/srv/clixsell/backend/backups',
        'backups': [
          for (final b in backups)
            {...b, 'integrityCheck': null, 'rowCounts': null},
        ],
      });
    }
    final dl = RegExp(r'^/api/admin/backups/([^/]+)/download$').firstMatch(path);
    if (dl != null && method == 'GET') {
      final name = Uri.decodeComponent(dl.group(1)!);
      if (!backups.any((b) => b['fileName'] == name)) {
        return _error(404, 'BACKUP_NOT_FOUND', 'No such backup');
      }
      return http.Response.bytes(utf8.encode('SQLite format 3 $name'), 200);
    }
    if (path == '/api/admin/backups' && method == 'POST') {
      final n = backups.length + 1;
      final backup = {
        'fileName':
            'clixsell-backup-20261116-1000${n.toString().padLeft(2, '0')}.db',
        'sizeBytes': 245760 + n,
        'createdAt': '2026-11-16T10:00:${n.toString().padLeft(2, '0')}',
        'integrityCheck': 'ok',
        'rowCounts': {
          'stores': stores.length,
          'users': users.length,
          'products': rows.length,
          'sales': sales.length,
          'returns': returns.length,
        },
      };
      backups.insert(0, backup);
      return _json(201, backup);
    }
    if (path == '/api/admin/stores' && method == 'GET') {
      return _json(200, stores.map(_storeJson).toList());
    }
    if (path == '/api/admin/stores' && method == 'POST') {
      final b = body();
      final name = (b['name'] as String? ?? '').trim();
      if (stores.any(
        (st) => (st['name'] as String).toLowerCase() == name.toLowerCase(),
      )) {
        return _error(
          409,
          'DUPLICATE_STORE_NAME',
          'A store with this name already exists',
          {'name': 'A store with this name already exists'},
        );
      }
      final id = addStore(name, address: b['address'] as String?);
      _find(stores, 'storeId', id)!['phone'] = b['phone'];
      return _json(201, _storeJson(_find(stores, 'storeId', id)!));
    }
    final store = RegExp(r'^/api/admin/stores/(\d+)(/.*)?$').firstMatch(path);
    if (store != null) {
      final id = int.parse(store.group(1)!);
      final st = _find(stores, 'storeId', id);
      if (st == null) {
        return _error(404, 'STORE_NOT_FOUND', 'Store $id was not found');
      }
      final rest = store.group(2) ?? '';
      if (rest == '' && method == 'PUT') {
        final b = body();
        st['name'] = b['name'];
        st['address'] = b['address'];
        st['phone'] = b['phone'];
        return _json(200, _storeJson(st));
      }
      if (rest == '/status' && method == 'PUT') {
        st['status'] = body()['status'];
        return _json(200, _storeJson(st));
      }
      if (rest.startsWith('/admins')) {
        return _staff(
          id,
          'STORE_ADMIN',
          rest.substring('/admins'.length),
          method,
          body,
        );
      }
    }
    return _error(400, 'BAD_REQUEST', 'Unexpected request');
  }

  http.Response _staff(
    int storeId,
    String role,
    String rest,
    String method,
    Map<String, dynamic> Function() body,
  ) {
    if (rest == '' && method == 'GET') {
      return _json(200, [
        for (final u in users)
          if (u['storeId'] == storeId && u['role'] == role) _userJson(u),
      ]);
    }
    if (rest == '/security-status' && method == 'GET' && role == 'CASHIER') {
      // Like the server: this store's Cashiers that still use a demo password.
      return _json(200, {
        'cashierIdsWithDemoPassword': [
          for (final u in users)
            if (u['storeId'] == storeId &&
                u['role'] == 'CASHIER' &&
                _isDemo(_passwords[u['username'] as String] ?? ''))
              u['userId'],
        ],
      });
    }
    if (rest == '' && method == 'POST') {
      final b = body();
      final username = (b['username'] as String? ?? '').trim().toLowerCase();
      if (_isDemo(b['password'] as String? ?? '')) {
        return _error(400, 'VALIDATION_FAILED', 'Some fields are not valid', {
          'password': demoPasswordMessage,
        });
      }
      final email = (b['email'] as String?)?.trim().toLowerCase();
      if (email != null &&
          email.isNotEmpty &&
          users.any((u) => u['email'] == email)) {
        return _error(
          409,
          'DUPLICATE_EMAIL',
          'This e-mail address is already used',
          {'email': 'This e-mail address is already used by another account'},
        );
      }
      if (userByName(username) != null) {
        return _error(
          409,
          'DUPLICATE_USERNAME',
          'This username is already taken',
          {'username': 'This username is already taken'},
        );
      }
      final id = addUser(
        username,
        b['password'] as String,
        role,
        storeId,
        fullName: (b['fullName'] as String).trim(),
      );
      if (email != null && email.isNotEmpty) {
        _find(users, 'userId', id)!['email'] = email;
      }
      return _json(201, _userJson(_find(users, 'userId', id)!));
    }
    final m = RegExp(r'^/(\d+)/(status|password)$').firstMatch(rest);
    if (m != null && method == 'PUT') {
      final id = int.parse(m.group(1)!);
      final u = _find(users, 'userId', id);
      if (u == null || u['storeId'] != storeId || u['role'] != role) {
        return _error(404, 'USER_NOT_FOUND', 'User $id was not found');
      }
      if (m.group(2) == 'status') {
        u['status'] = body()['status'];
        if (u['status'] == 'INACTIVE') _sessions.removeWhere((_, v) => v == id);
      } else {
        final next = body()['password'] as String;
        if (_isDemo(next)) {
          return _error(400, 'VALIDATION_FAILED', 'Some fields are not valid', {
            'password': demoPasswordMessage,
          });
        }
        _passwords[u['username'] as String] = next;
        _sessions.removeWhere((_, v) => v == id);
      }
      return _json(200, _userJson(u));
    }
    return _error(400, 'BAD_REQUEST', 'Unexpected request');
  }

  http.Response _products(
    int storeId,
    String path,
    String method,
    Map<String, dynamic> Function() body,
  ) {
    final mine = rows.where((r) => r['storeId'] == storeId).toList();
    if (path == '/api/products' && method == 'GET') {
      if (productsUnavailable) throw http.ClientException('Connection reset');
      mine.sort(
        (a, b) => (b['productId'] as int).compareTo(a['productId'] as int),
      );
      return _json(200, mine);
    }
    if (path == '/api/products/generate-barcode') {
      return _json(200, {'barcode': '7290000000017'});
    }
    if (path == '/api/products' && method == 'POST') {
      final b = body();
      if (_barcodeTaken(mine, b['barcode'] as String, null)) {
        return _duplicate(b['barcode'] as String);
      }
      final supplier = (b['supplierName'] as String? ?? '')
          .trim()
          .toLowerCase();
      if (inactiveSuppliers.contains(supplier)) {
        return _error(409, 'SUPPLIER_INACTIVE', 'Supplier is inactive', {
          'supplierName': 'Supplier is inactive',
        });
      }
      final row = _productRow(_nextProductId++, storeId, b);
      rows.add(row);
      return _json(201, row);
    }
    // M5.1: stock history (manual changes recorded by this fake; newest first)
    final history = RegExp(r'^/api/products/(\d+)/stock-history$').firstMatch(path);
    if (history != null && method == 'GET') {
      final id = int.parse(history.group(1)!);
      final p = _find(mine, 'productId', id);
      if (p == null) return _error(404, 'PRODUCT_NOT_FOUND', 'Product $id was not found');
      return _json(200, {
        'productId': id,
        'name': p['name'],
        'currentQuantity': p['quantity'],
        'entries': [for (final e in stockAdjustments.reversed) if (e['productId'] == id) e],
        'truncated': false,
      });
    }
    final match = RegExp(r'^/api/products/(\d+)$').firstMatch(path);
    if (match != null) {
      final id = int.parse(match.group(1)!);
      final existing = _find(
        mine,
        'productId',
        id,
      ); // other stores' products: not found
      if (existing == null) {
        return _error(404, 'PRODUCT_NOT_FOUND', 'Product $id was not found');
      }
      if (method == 'GET') return _json(200, existing);
      if (method == 'DELETE') {
        rows.remove(existing);
        return http.Response('', 204);
      }
      if (method == 'PUT') {
        final b = body();
        if (_barcodeTaken(mine, b['barcode'] as String, id)) {
          return _duplicate(b['barcode'] as String);
        }
        final row = _productRow(
          id,
          storeId,
          b,
          createdAt: existing['createdAt'] as String,
        );
        rows[rows.indexOf(existing)] = row;
        if (row['quantity'] != existing['quantity']) {
          stockAdjustments.add({
            'productId': id,
            'kind': 'ADJUSTED',
            'at': '2026-11-29T10:00:${stockAdjustments.length.toString().padLeft(2, '0')}',
            'change': (row['quantity'] as int) - (existing['quantity'] as int),
            'quantityAfter': row['quantity'],
            'user': 'Store Admin',
            'reason': b['stockReason'],
            'reference': null,
          });
        }
        return _json(200, row);
      }
    }
    return _error(400, 'BAD_REQUEST', 'Unexpected request');
  }

  // ── POS (mirrors SaleService / ReturnService of the backend) ─────────────

  double _money(num v) => (v * 100).round() / 100;

  double _taxRate(int storeId) =>
      ((_find(stores, 'storeId', storeId)?['taxRate']) as num?)?.toDouble() ??
      16.0;

  double _maxDiscount(int storeId) =>
      ((_find(stores, 'storeId', storeId)?['maxDiscountPercent']) as num?)
          ?.toDouble() ??
      10.0;

  Future<http.Response> _pos(
    Map<String, dynamic> user,
    int storeId,
    String path,
    String method,
    Map<String, dynamic> Function() body,
    http.Request request,
  ) async {
    final mine = sales.where((x) => x['storeId'] == storeId).toList();
    if (path == '/api/sales/suspended' && method == 'GET') {
      return _json(
        200,
        mine
            .where((x) => x['status'] == 'SUSPENDED')
            .toList()
            .reversed
            .toList(),
      );
    }
    if (path == '/api/sales/lookup') {
      final code = (request.url.queryParameters['code'] ?? '').trim();
      for (final x in mine) {
        if (x['status'] == 'COMPLETED' &&
            ((x['invoiceNumber'] as String).toUpperCase() ==
                    code.toUpperCase() ||
                x['receiptCode'] == code)) {
          return _json(200, x);
        }
      }
      return _error(
        404,
        'SALE_NOT_FOUND',
        "No completed invoice or receipt '$code' in this store",
      );
    }
    if (path == '/api/returns' && method == 'POST') {
      final b = body();
      returnRequestKeys.add(b['requestKey'] as String?);
      final refuse = refuseCashRefund;
      if (refuse != null) {
        return _json(409, {
          'status': 409,
          'code': 'DRAWER_INSUFFICIENT',
          'message': 'The drawer does not have enough cash for this refund',
          'fieldErrors': {
            'available': refuse.available,
            'required': refuse.required,
          },
        });
      }
      return _return(user, storeId, b);
    }

    final suspendedId = RegExp(
      r'^/api/sales/suspended/(\d+)$',
    ).firstMatch(path);
    if (suspendedId != null && method == 'DELETE') {
      final sale = _find(mine, 'saleId', int.parse(suspendedId.group(1)!));
      if (sale == null) {
        return _error(404, 'SALE_NOT_FOUND', 'Invoice was not found');
      }
      if (sale['status'] != 'SUSPENDED') {
        return _error(
          409,
          'SALE_NOT_SUSPENDED',
          'Only a suspended invoice can be canceled',
        );
      }
      sale['status'] = 'CANCELED';
      return _json(200, sale);
    }
    final getId = RegExp(r'^/api/sales/(\d+)$').firstMatch(path);
    if (getId != null && method == 'GET') {
      final sale = _find(mine, 'saleId', int.parse(getId.group(1)!));
      return sale == null
          ? _error(404, 'SALE_NOT_FOUND', 'Invoice was not found')
          : _json(200, sale);
    }
    final complete = path == '/api/sales' && method == 'POST';
    final suspendNew = path == '/api/sales/suspended' && method == 'POST';
    if (complete || suspendNew || (suspendedId != null && method == 'PUT')) {
      final b = body();
      final saleId = suspendedId != null
          ? int.parse(suspendedId.group(1)!)
          : b['saleId'] as int?;
      if (complete) checkoutBodies.add(b);
      // Offline & Sync M1: the same request id in the same store returns the sale it completed
      final key = complete ? b['clientRequestId'] as String? : null;
      if (key != null) {
        final done = sales
            .where(
              (x) => x['storeId'] == storeId && x['clientRequestId'] == key,
            )
            .firstOrNull;
        if (done != null) {
          final same =
              jsonEncode(_lineKey(b['items'] as List)) ==
                  jsonEncode(done['_lineKey']) &&
              b['paymentMethod'] == done['paymentMethod'];
          if (!same) {
            return _error(
              409,
              'REQUEST_KEY_USED',
              'This request id was already used for a different sale',
            );
          }
          // as the real server: the cash amount is not stored; the change is worked out again from this request
          final received = b['cashReceived'] as num?;
          return _json(200, {
            ...done,
            if (received != null) 'cashReceived': received.toDouble(),
            if (received != null)
              'changeDue':
                  ((received * 100).round() -
                      ((done['total'] as double) * 100).round()) /
                  100,
          });
        }
      }
      final saved = _saveSale(
        user,
        storeId,
        b,
        saleId: suspendNew ? null : saleId,
        complete: complete,
      );
      if (key != null && saved.statusCode == 201) {
        final savedId = (jsonDecode(saved.body) as Map)['saleId'];
        final sale = sales.firstWhere((x) => x['saleId'] == savedId);
        sale['clientRequestId'] = key;
        sale['_lineKey'] = _lineKey(b['items'] as List);
      }
      if (complete && saved.statusCode == 201 && loseSaleResponses > 0) {
        loseSaleResponses--;
        throw http.ClientException('Connection reset after the sale was saved');
      }
      return saved;
    }
    return _error(400, 'BAD_REQUEST', 'Unexpected request');
  }

  /// The lines of a checkout, merged per product/package and sorted (to compare retries).
  static List<String> _lineKey(List items) {
    final m = <String, int>{};
    for (final l in items) {
      final x = l as Map;
      final k = '${x['productId']}/${x['packageId']}';
      m[k] = (m[k] ?? 0) + (x['quantity'] as num).toInt();
    }
    return [
      for (final e
          in (m.entries.toList()..sort((a, b) => a.key.compareTo(b.key))))
        '${e.key}=${e.value}',
    ];
  }

  http.Response _saveSale(
    Map<String, dynamic> user,
    int storeId,
    Map<String, dynamic> b, {
    required int? saleId,
    required bool complete,
  }) {
    final lines = (b['items'] as List<dynamic>? ?? const []);
    if (lines.isEmpty) {
      return _error(400, 'VALIDATION_FAILED', 'Some fields are not valid', {
        'items': 'Add at least one product to the invoice',
      });
    }
    Map<String, dynamic>? existing;
    if (saleId != null) {
      existing = _find(
        sales.where((x) => x['storeId'] == storeId).toList(),
        'saleId',
        saleId,
      );
      if (existing == null) {
        return _error(404, 'SALE_NOT_FOUND', 'Invoice was not found');
      }
      if (existing['status'] != 'SUSPENDED') {
        return _error(
          409,
          'SALE_NOT_SUSPENDED',
          'Invoice is no longer suspended',
        );
      }
    }
    final items = <Map<String, dynamic>>[];
    for (final l in lines) {
      final m = l as Map<String, dynamic>;
      final product = rows
          .where(
            (r) => r['productId'] == m['productId'] && r['storeId'] == storeId,
          )
          .firstOrNull;
      if (product == null) {
        return _error(
          404,
          'PRODUCT_NOT_FOUND',
          'Product ${m['productId']} is not available in this store',
        );
      }
      final qty = m['quantity'] as int;
      final price = (product['sellingPrice'] as num).toDouble();
      items.add({
        'saleItemId': _nextSaleItemId++,
        'productId': product['productId'],
        'productName': product['name'],
        'barcode': product['barcode'],
        'quantity': qty,
        'unitPrice': price,
        'lineTotal': _money(price * qty),
        'returnedQuantity': 0,
        'returnableQuantity': qty,
      });
    }
    final subtotal = _money(
      items.fold<double>(0, (a, i) => a + (i['lineTotal'] as double)),
    );
    final dv = (b['discountValue'] as num?)?.toDouble() ?? 0;
    final discount = _money(
      b['discountType'] == 'PERCENT' ? subtotal * dv / 100 : dv,
    );
    if (discount > _money(subtotal * _maxDiscount(storeId) / 100)) {
      return _error(400, 'VALIDATION_FAILED', 'Some fields are not valid', {
        'discountValue': 'Discount cannot be more than 10% of the subtotal',
      });
    }
    final rate = _taxRate(storeId);
    final tax = _money((subtotal - discount) * rate / 100);
    if (complete) {
      if (b['paymentMethod'] == null) {
        return _error(400, 'VALIDATION_FAILED', 'Some fields are not valid', {
          'paymentMethod': 'Choose a payment method',
        });
      }
      // Same rule as the server (SaleService.cashChange): the amount received
      // is for CASH only and must cover the total; nothing changes otherwise.
      final received = b['cashReceived'] as num?;
      if (received != null) {
        final totalCents = (_money(subtotal - discount + tax) * 100).round();
        final receivedCents = (received * 100).round();
        if (b['paymentMethod'] != 'CASH') {
          return _error(400, 'VALIDATION_FAILED', 'Some fields are not valid', {
            'cashReceived': 'The amount received is only for cash payments',
          });
        }
        if (receivedCents < totalCents) {
          return _error(400, 'VALIDATION_FAILED', 'Some fields are not valid', {
            'cashReceived': 'still to pay',
          });
        }
        cashReceivedLog.add(received.toDouble());
      }
      final currency = b['cashCurrency'] as String?;
      if (currency != null && currency != 'ILS') {
        final rate = [for (final x in fxRates['rates'] as List) x as Map<String, dynamic>]
            .where((r) => r['currency'] == currency)
            .firstOrNull;
        if (rate == null) return _error(409, 'RATE_UNAVAILABLE', 'No rate');
        if (rate['appliedRateId'] != b['appliedRateId']) return _error(409, 'RATE_CHANGED', 'The rate changed');
        final units = currency == 'JOD' ? 1000 : 100;
        final text = b['cashReceivedForeign'] as String;
        final p2 = text.split('.');
        final minor = int.parse(p2[0]) * units + int.parse((p2.length > 1 ? p2[1] : '').padRight(units == 1000 ? 3 : 2, '0'));
        final converted = minor * (rate['ppm'] as int) * 100 ~/ (1000000 * units);
        final totalCents = (_money(subtotal - discount + tax) * 100).round();
        if (converted < totalCents) {
          return _error(400, 'VALIDATION_FAILED', 'Some fields are not valid', {'cashReceivedForeign': 'still to pay'});
        }
        String ils(int c) => '${c ~/ 100}.${(c % 100).toString().padLeft(2, '0')}';
        _fxQuote = {
          'currency': currency,
          'tendered': text,
          'appliedRateId': rate['appliedRateId'],
          'rate': rate['rate'],
          'ppm': rate['ppm'],
          'basis': rate['basis'],
          'rateBusinessDate': rate['businessDate'],
          'sourceText': rate['sourceText'],
          'converted': ils(converted),
          'payable': ils(totalCents),
          'change': ils(converted - totalCents),
        };
      } else {
        _fxQuote = null;
      }
      final shortages = <String, String>{};
      for (final i in items) {
        final p = rowById(i['productId'] as int)!;
        if ((p['quantity'] as int) < (i['quantity'] as int)) {
          shortages[i['productName'] as String] =
              'Only ${p['quantity']} left in stock';
        }
      }
      if (shortages.isNotEmpty) {
        return _error(409, 'INSUFFICIENT_STOCK', 'Not enough stock', shortages);
      }
      for (final i in items) {
        final p = rowById(i['productId'] as int)!;
        _setQuantity(p, (p['quantity'] as int) - (i['quantity'] as int));
      }
    }
    if (complete) {
      for (final i in items) {
        unitCosts[i['saleItemId'] as int] =
            (rowById(i['productId'] as int)?['costPrice'] as num?)?.toDouble();
      }
    }
    final number =
        existing?['invoiceNumber'] as String? ?? _nextInvoice(storeId);
    final sale = {
      'saleId': existing?['saleId'] ?? _nextSaleId++,
      'storeId': storeId,
      'invoiceNumber': number,
      'status': complete ? 'COMPLETED' : 'SUSPENDED',
      'cashierName': user['fullName'],
      'items': items,
      'itemCount': items.length,
      'subtotal': subtotal,
      'discount': discount,
      'taxRate': rate,
      'tax': tax,
      'total': _money(subtotal - discount + tax),
      'paymentMethod': complete ? b['paymentMethod'] : null,
      'receiptCode': complete
          ? 'CLIXSELL-TEST${_nextSaleId.toString().padLeft(4, '0')}'
          : null,
      'createdAt': existing?['createdAt'] ?? saleTime,
      'completedAt': complete ? saleTime : null,
    };
    if (existing != null) {
      sales[sales.indexOf(existing)] = sale;
    } else {
      sales.add(sale);
    }
    if (complete && _fxQuote != null) {
      sale['fx'] = _fxQuote;
      return _json(201, sale);
    }
    final received = complete ? b['cashReceived'] as num? : null;
    if (received != null) {
      // In the answer only (the real server does not store it before V7).
      return _json(201, {
        ...sale,
        'cashReceived': received.toDouble(),
        'changeDue':
            ((received * 100).round() -
                ((sale['total'] as double) * 100).round()) /
            100,
      });
    }
    return _json(complete || existing == null ? 201 : 200, sale);
  }

  String _nextInvoice(int storeId) {
    final n = _invoiceCounter[storeId] ?? 1;
    _invoiceCounter[storeId] = n + 1;
    return 'INV-${n.toString().padLeft(6, '0')}';
  }

  void _setQuantity(Map<String, dynamic> row, int quantity) {
    final min = row['minStock'] as int;
    row['quantity'] = quantity;
    row['stockStatus'] = quantity <= 0
        ? 'OUT_OF_STOCK'
        : (quantity <= min ? 'LOW_STOCK' : 'IN_STOCK');
    row['stockValue'] = (row['sellingPrice'] as double) * quantity;
  }

  http.Response _return(
    Map<String, dynamic> user,
    int storeId,
    Map<String, dynamic> b,
  ) {
    final sale = _find(
      sales.where((x) => x['storeId'] == storeId).toList(),
      'saleId',
      b['saleId'] as int,
    );
    if (sale == null) {
      return _error(404, 'SALE_NOT_FOUND', 'Invoice was not found');
    }
    final item = (sale['items'] as List)
        .cast<Map<String, dynamic>>()
        .where((i) => i['saleItemId'] == b['saleItemId'])
        .firstOrNull;
    if (item == null) {
      return _error(404, 'SALE_ITEM_NOT_FOUND', 'Not on the invoice');
    }
    final qty = b['quantity'] as int;
    if (qty > (item['returnableQuantity'] as int)) {
      return _error(400, 'VALIDATION_FAILED', 'Some fields are not valid', {
        'quantity':
            'Only ${item['returnableQuantity']} of this product can still be returned',
      });
    }
    item['returnedQuantity'] = (item['returnedQuantity'] as int) + qty;
    item['returnableQuantity'] = (item['returnableQuantity'] as int) - qty;
    final p = rowById(item['productId'] as int);
    if (p != null) _setQuantity(p, (p['quantity'] as int) + qty);
    final refund = _money(
      (sale['total'] as double) *
          (item['lineTotal'] as double) /
          (sale['subtotal'] as double) *
          qty /
          (item['quantity'] as int),
    );
    final r = {
      'returnId': returns.length + 1,
      'invoiceNumber': sale['invoiceNumber'],
      'productName': item['productName'],
      'quantity': qty,
      'reason': b['reason'],
      'refundAmount': refund,
      'refundMethod': sale['paymentMethod'],
      'returnDate': saleTime,
      'storeId': storeId,
      'saleId': sale['saleId'],
      'saleItemId': item['saleItemId'],
      'stillReturnable': item['returnableQuantity'],
    };
    returns.add(r);
    return _json(201, r);
  }

  // ── Reports (same rules as the backend ReportService) ──────────────────

  http.Response _reports(int storeId, String path, Map<String, String> q) {
    double r2(num v) => (v * 100).round() / 100;
    List<Map<String, dynamic>> done(String from, String toExcl) => sales
        .where((x) => x['storeId'] == storeId && x['status'] == 'COMPLETED')
        .where(
          (x) =>
              (x['completedAt'] as String).compareTo(from) >= 0 &&
              (x['completedAt'] as String).compareTo(toExcl) < 0,
        )
        .toList();
    List<Map<String, dynamic>> rets(String from, String toExcl) => returns
        .where((x) => x['storeId'] == storeId)
        .where(
          (x) =>
              (x['returnDate'] as String).compareTo(from) >= 0 &&
              (x['returnDate'] as String).compareTo(toExcl) < 0,
        )
        .toList();
    String iso(DateTime d) =>
        '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    double sum(List<Map<String, dynamic>> l, String k) =>
        l.fold<double>(0, (a, x) => a + (x[k] as num).toDouble());

    if (path == '/api/reports/inventory') {
      final mine = rows.where((r) => r['storeId'] == storeId).toList();
      final cats = <String, List<Map<String, dynamic>>>{};
      for (final r in mine) {
        cats.putIfAbsent(r['category'] as String, () => []).add(r);
      }
      final reorder = mine.where((r) => r['stockStatus'] != 'IN_STOCK').toList()
        ..sort((a, b) {
          final ao = a['stockStatus'] == 'OUT_OF_STOCK' ? 0 : 1;
          final bo = b['stockStatus'] == 'OUT_OF_STOCK' ? 0 : 1;
          return ao != bo
              ? ao - bo
              : (a['quantity'] as int) - (b['quantity'] as int);
        });
      return _json(200, {
        'totalProducts': mine.length,
        'totalUnits': mine.fold<int>(0, (a, r) => a + (r['quantity'] as int)),
        'inventoryValue': r2(sum(mine, 'stockValue')),
        'inStock': mine.where((r) => r['stockStatus'] == 'IN_STOCK').length,
        'lowStock': mine.where((r) => r['stockStatus'] == 'LOW_STOCK').length,
        'outOfStock': mine
            .where((r) => r['stockStatus'] == 'OUT_OF_STOCK')
            .length,
        'categories': [
          for (final e
              in (cats.entries.toList()
                ..sort((a, b) => a.key.compareTo(b.key))))
            {
              'category': e.key,
              'products': e.value.length,
              'units': e.value.fold<int>(
                0,
                (a, r) => a + (r['quantity'] as int),
              ),
              'value': r2(sum(e.value, 'stockValue')),
            },
        ],
        'reorder': [
          for (final r in reorder)
            {
              'productId': r['productId'],
              'name': r['name'],
              'barcode': r['barcode'],
              'category': r['category'],
              'quantity': r['quantity'],
              'minStock': r['minStock'],
              'stockStatus': r['stockStatus'],
              'supplierName': r['supplierName'],
            },
        ],
      });
    }

    if (path == '/api/reports/monthly-sales') {
      final year = int.tryParse(q['year'] ?? '');
      if (year == null) {
        return _error(400, 'VALIDATION_FAILED', 'Year is required');
      }
      final months = [
        for (var m = 1; m <= 12; m++)
          () {
            final f = '$year-${m.toString().padLeft(2, '0')}-01T00:00:00';
            final t = iso(DateTime(year, m + 1, 1));
            final sl = done(f, '${t}T00:00:00');
            final rl = rets(f, '${t}T00:00:00');
            return {
              'month': m,
              'grossSales': r2(sum(sl, 'total')),
              'refunds': r2(sum(rl, 'refundAmount')),
              'netSales': r2(sum(sl, 'total') - sum(rl, 'refundAmount')),
              'invoices': sl.length,
            };
          }(),
      ];
      return _json(200, {
        'year': year,
        'months': months,
        'totalNetSales': r2(
          months.fold<double>(0, (a, m) => a + (m['netSales'] as double)),
        ),
      });
    }

    final fromD = DateTime.tryParse(q['from'] ?? '');
    final toD = DateTime.tryParse(q['to'] ?? '');
    if (fromD == null || toD == null || toD.isBefore(fromD)) {
      return _error(400, 'VALIDATION_FAILED', 'Invalid period');
    }
    final from = '${iso(fromD)}T00:00:00';
    final toExcl = '${iso(toD.add(const Duration(days: 1)))}T00:00:00';

    if (path == '/api/reports/daily-sales') {
      return _json(200, [
        for (
          var d = fromD;
          !d.isAfter(toD);
          d = DateTime(d.year, d.month, d.day + 1)
        )
          () {
            final f = '${iso(d)}T00:00:00';
            final t = '${iso(DateTime(d.year, d.month, d.day + 1))}T00:00:00';
            final sl = done(f, t);
            final rl = rets(f, t);
            return {
              'date': iso(d),
              'grossSales': r2(sum(sl, 'total')),
              'refunds': r2(sum(rl, 'refundAmount')),
              'netSales': r2(sum(sl, 'total') - sum(rl, 'refundAmount')),
              'invoices': sl.length,
            };
          }(),
      ]);
    }

    if (path == '/api/reports/top-products') {
      final limit = int.tryParse(q['limit'] ?? '7') ?? 7;
      final byProduct = <String, Map<String, dynamic>>{};
      void add(Map<String, dynamic> i, int units, double value) {
        final key = '${i['productId'] ?? 'name:${i['productName']}'}';
        final e = byProduct.putIfAbsent(
          key,
          () => {
            'productId': i['productId'],
            'name': i['productName'],
            'units': 0,
            'value': 0.0,
          },
        );
        e['units'] = (e['units'] as int) + units;
        e['value'] = (e['value'] as double) + value;
      }

      for (final sale in done(from, toExcl)) {
        for (final i in (sale['items'] as List).cast<Map<String, dynamic>>()) {
          add(
            i,
            i['quantity'] as int,
            (sale['total'] as double) *
                (i['lineTotal'] as double) /
                (sale['subtotal'] as double),
          );
        }
      }
      for (final r in rets(from, toExcl)) {
        final i = _itemOfReturn(r);
        add(i, -(r['quantity'] as int), -(r['refundAmount'] as num).toDouble());
      }
      final rowsAll = byProduct.values.toList();
      final total = rowsAll.fold<double>(
        0,
        (a, e) => a + (e['value'] as double),
      );
      final units = rowsAll.fold<int>(0, (a, e) => a + (e['units'] as int));
      final all =
          rowsAll
              .where(
                (e) => (e['units'] as int) > 0 && (e['value'] as double) > 0,
              )
              .toList()
            ..sort(
              (a, b) => (b['value'] as double).compareTo(a['value'] as double),
            );
      final top = all.take(limit).toList();
      final topValue = top.fold<double>(
        0,
        (a, e) => a + (e['value'] as double),
      );
      return _json(200, {
        'from': iso(fromD),
        'to': iso(toD),
        'totalSalesValue': r2(total),
        'totalUnits': units,
        'products': [
          for (final e in top)
            {
              'productId': e['productId'],
              'name': e['name'],
              'units': e['units'],
              'salesValue': r2(e['value'] as double),
              'share': total <= 0
                  ? 0.0
                  : r2((e['value'] as double) * 100 / total),
            },
        ],
        'othersValue': r2(total - topValue),
        'othersUnits':
            units - top.fold<int>(0, (a, e) => a + (e['units'] as int)),
      });
    }

    if (path == '/api/reports/summary') {
      final sl = done(from, toExcl);
      final rl = rets(from, toExcl);
      final monthly =
          fromD.day == 1 &&
          toD.day == DateTime(toD.year, toD.month + 1, 0).day &&
          fromD.month == toD.month &&
          fromD.year == toD.year;
      final yearly =
          fromD.month == 1 &&
          fromD.day == 1 &&
          toD.month == 12 &&
          toD.day == 31 &&
          fromD.year == toD.year;
      final pf = yearly
          ? DateTime(fromD.year - 1, 1, 1)
          : monthly
          ? DateTime(fromD.year, fromD.month - 1, 1)
          : fromD.subtract(Duration(days: toD.difference(fromD).inDays + 1));
      final pt = yearly
          ? DateTime(fromD.year - 1, 12, 31)
          : monthly
          ? DateTime(fromD.year, fromD.month, 0)
          : fromD.subtract(const Duration(days: 1));
      final pfs = '${iso(pf)}T00:00:00';
      final pts = '${iso(pt.add(const Duration(days: 1)))}T00:00:00';
      final psl = done(pfs, pts);
      final prl = rets(pfs, pts);
      final gross = sum(sl, 'total');
      return _json(200, {
        'from': iso(fromD),
        'to': iso(toD),
        'grossSales': r2(gross),
        'discounts': r2(sum(sl, 'discount')),
        'tax': r2(sum(sl, 'tax')),
        'refunds': r2(sum(rl, 'refundAmount')),
        'netSales': r2(gross - sum(rl, 'refundAmount')),
        'invoiceCount': sl.length,
        'returnCount': rl.length,
        'unitsSold': sl.fold<int>(
          0,
          (a, x) =>
              a +
              (x['items'] as List).fold<int>(
                0,
                (b, i) => b + ((i as Map)['quantity'] as int),
              ),
        ),
        'unitsReturned': rl.fold<int>(0, (a, x) => a + (x['quantity'] as int)),
        'netUnitsSold':
            _units(sl) - rl.fold<int>(0, (a, x) => a + (x['quantity'] as int)),
        'averageInvoice': sl.isEmpty ? 0.0 : r2(gross / sl.length),
        'previous': {
          'from': iso(pf),
          'to': iso(pt),
          'netSales': r2(sum(psl, 'total') - sum(prl, 'refundAmount')),
          'invoiceCount': psl.length,
          'netUnitsSold':
              _units(psl) -
              prl.fold<int>(0, (a, x) => a + (x['quantity'] as int)),
          'profit':
              _profit(sl, rl)['complete'] == true &&
                  _profit(psl, prl)['complete'] == true
              ? _profit(psl, prl)['amount']
              : null,
        },
        'profit': _profit(sl, rl),
      });
    }
    return _error(404, 'NOT_FOUND', 'Unknown report');
  }

  int _units(List<Map<String, dynamic>> sales) => sales.fold<int>(
    0,
    (a, x) =>
        a +
        (x['items'] as List).fold<int>(
          0,
          (b, i) => b + ((i as Map)['quantity'] as int),
        ),
  );

  Map<String, dynamic> _itemOfReturn(Map<String, dynamic> r) {
    final sale = sales.firstWhere((x) => x['saleId'] == r['saleId']);
    return (sale['items'] as List).cast<Map<String, dynamic>>().firstWhere(
      (i) => i['saleItemId'] == r['saleItemId'],
    );
  }

  /// Same rule as the backend: revenue without tax after the invoice discount
  /// − the cost saved at sale time; returns subtracted on their date.
  Map<String, dynamic> _profit(
    List<Map<String, dynamic>> sl,
    List<Map<String, dynamic>> rl,
  ) {
    double r2(num v) => (v * 100).round() / 100;
    var lines = 0, missing = 0;
    var revenue = 0.0, covered = 0.0, cost = 0.0;
    void line(
      Map<String, dynamic> sale,
      Map<String, dynamic> i,
      int units,
      int sign,
    ) {
      lines++;
      final rev =
          (i['lineTotal'] as double) *
          ((sale['subtotal'] as double) - (sale['discount'] as double)) /
          (sale['subtotal'] as double) *
          units /
          (i['quantity'] as int);
      revenue += sign * rev;
      final c = unitCosts[i['saleItemId']];
      if (c == null) {
        missing++;
      } else {
        covered += sign * rev;
        cost += sign * c * units;
      }
    }

    for (final sale in sl) {
      for (final i in (sale['items'] as List).cast<Map<String, dynamic>>()) {
        line(sale, i, i['quantity'] as int, 1);
      }
    }
    for (final r in rl) {
      line(
        sales.firstWhere((x) => x['saleId'] == r['saleId']),
        _itemOfReturn(r),
        r['quantity'] as int,
        -1,
      );
    }
    if (missing == 0) {
      return {
        'status': 'COMPLETE',
        'available': true,
        'complete': true,
        'amount': r2(covered - cost),
        'revenueExTax': r2(revenue),
        'coveredRevenueExTax': r2(covered),
        'costOfGoods': r2(cost),
        'coveragePercent': 100.0,
        'linesWithoutCost': 0,
        'reason': null,
      };
    }
    if (missing == lines) {
      return {
        'status': 'NOT_AVAILABLE',
        'available': false,
        'complete': false,
        'amount': null,
        'revenueExTax': r2(revenue),
        'coveredRevenueExTax': 0.0,
        'costOfGoods': 0.0,
        'coveragePercent': 0.0,
        'linesWithoutCost': missing,
        'reason': 'NO_COST_PRICE',
      };
    }
    return {
      'status': 'PARTIAL',
      'available': true,
      'complete': false,
      'amount': r2(covered - cost),
      'revenueExTax': r2(revenue),
      'coveredRevenueExTax': r2(covered),
      'costOfGoods': r2(cost),
      'coveragePercent': revenue > 0
          ? r2((covered * 100 / revenue).clamp(0, 100))
          : null,
      'linesWithoutCost': missing,
      'reason': 'MISSING_COST',
    };
  }

  bool _barcodeTaken(
    List<Map<String, dynamic>> mine,
    String barcode,
    int? exceptId,
  ) => mine.any((r) => r['barcode'] == barcode && r['productId'] != exceptId);

  static http.Response _duplicate(String barcode) => _error(
    409,
    'DUPLICATE_BARCODE',
    'Another product in this store already uses barcode $barcode',
    {'barcode': 'Another product in this store already uses barcode $barcode'},
  );

  static http.Response _forbidden() =>
      _error(403, 'FORBIDDEN', 'You are not allowed to do this');

  /// Builds a ProductResponse row, including the backend's business-logic
  /// results (stockStatus, stockValue).
  static Map<String, dynamic> _productRow(
    int id,
    int storeId,
    Map<String, dynamic> body, {
    String createdAt = '2025-06-01T12:00:00',
  }) {
    final quantity = (body['quantity'] as num).toInt();
    final minStock = (body['minStock'] as num).toInt();
    final price = (body['sellingPrice'] as num).toDouble();
    final status = quantity <= 0
        ? 'OUT_OF_STOCK'
        : quantity <= minStock
        ? 'LOW_STOCK'
        : 'IN_STOCK';
    return {
      'productId': id,
      'storeId': storeId,
      'name': body['name'],
      'barcode': body['barcode'],
      'category': body['category'],
      'sellingPrice': price,
      'quantity': quantity,
      'minStock': minStock,
      'supplierId': 1,
      'supplierName': body['supplierName'],
      'stockStatus': status,
      'stockValue': price * quantity,
      'image': body['image'],
      'imageName': body['imageName'],
      'costPrice': (body['costPrice'] as num?)?.toDouble(),
      'createdAt': createdAt,
      'updatedAt': '2025-06-01T12:00:00',
    };
  }

  static http.Response _error(
    int status,
    String code,
    String message, [
    Map<String, String> fieldErrors = const {},
  ]) => _json(status, {
    'status': status,
    'code': code,
    'message': message,
    'fieldErrors': fieldErrors,
  });

  static http.Response _json(int status, Object body) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );
}
