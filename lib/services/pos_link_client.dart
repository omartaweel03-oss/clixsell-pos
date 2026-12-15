import 'api_http.dart';

export 'api_http.dart' show ApiException;

/// The pairing QR code's prefix. Product barcodes are digits only, so the two can never be confused;
/// the product scanner also reads retail 1D formats only, and the pairing scanner QR codes only.
const posLinkQrPrefix = 'CLIXSELL-PAIR:1:';

/// True when [code] has the shape of a ClixSell pairing code (checked again by the server).
bool isPairingCode(String code) =>
    RegExp(r'^CLIXSELL-PAIR:1:[A-Za-z0-9_-]{16,64}:[A-Za-z0-9_-]{16,64}$').hasMatch(code);

/// A pairing created by the desktop POS: what the QR shows and when it ends.
class PairingCode {
  const PairingCode({
    required this.pairingId,
    required this.qrCode,
    required this.expiresInSeconds,
    this.serverAddresses = const [],
  });

  factory PairingCode.fromJson(Map<String, dynamic> j) => PairingCode(
    pairingId: j['pairingId'] as String,
    qrCode: j['qrCode'] as String,
    expiresInSeconds: (j['expiresInSeconds'] as num?)?.toInt() ?? 120,
    serverAddresses: [for (final a in (j['serverAddresses'] as List? ?? const [])) '$a'],
  );

  final String pairingId;
  final String qrCode;
  final int expiresInSeconds;

  /// This computer's private-network addresses (for the phone's server setting).
  final List<String> serverAddresses;
}

/// One product the phone sent, as delivered to the desktop.
class DeliveredItem {
  const DeliveredItem({
    required this.clientItemId,
    required this.cartId,
    required this.productId,
    required this.quantity,
    this.packageId,
  });

  factory DeliveredItem.fromJson(Map<String, dynamic> j) => DeliveredItem(
    clientItemId: j['clientItemId'] as String,
    cartId: j['cartId'] as String,
    productId: '${j['productId']}',
    quantity: (j['quantity'] as num).toInt(),
    packageId: (j['packageId'] as num?)?.toInt(),
  );

  final String clientItemId;
  final String cartId;
  final String productId;
  final int quantity;
  final int? packageId;
}

class DesktopPollResult {
  const DesktopPollResult({
    required this.state,
    required this.phoneConnected,
    required this.items,
    this.closeReason,
  });

  factory DesktopPollResult.fromJson(Map<String, dynamic> j) => DesktopPollResult(
    state: j['state'] as String? ?? 'CLOSED',
    phoneConnected: j['phoneConnected'] == true,
    closeReason: j['closeReason'] as String?,
    items: [
      for (final i in (j['items'] as List? ?? const []))
        DeliveredItem.fromJson(Map<String, dynamic>.from(i as Map)),
    ],
  );

  final String state;
  final bool phoneConnected;
  final String? closeReason;
  final List<DeliveredItem> items;
}

/// The link as the phone sees it.
class LinkState {
  const LinkState({
    required this.pairingId,
    required this.state,
    required this.desktopOnline,
    required this.accepting,
    this.desktopName,
    this.cartId,
    this.closeReason,
  });

  factory LinkState.fromJson(Map<String, dynamic> j) => LinkState(
    pairingId: j['pairingId'] as String,
    state: j['state'] as String? ?? 'CLOSED',
    desktopOnline: j['desktopOnline'] == true,
    accepting: j['accepting'] == true,
    desktopName: j['desktopName'] as String?,
    cartId: j['cartId'] as String?,
    closeReason: j['closeReason'] as String?,
  );

  final String pairingId;
  final String state;
  final bool desktopOnline;
  final bool accepting;
  final String? desktopName;
  final String? cartId;
  final String? closeReason;

  bool get connected => state == 'CONNECTED';
}

/// One item the phone sent, and what happened to it.
class TransferView {
  const TransferView({required this.clientItemId, required this.status, this.outcome});

  factory TransferView.fromJson(Map<String, dynamic> j) => TransferView(
    clientItemId: j['clientItemId'] as String,
    status: j['status'] as String? ?? 'QUEUED',
    outcome: j['outcome'] as String?,
  );

  final String clientItemId;

  /// QUEUED, DELIVERING, UNCONFIRMED or DONE.
  final String status;

  /// When DONE: ADDED, STOCK_LIMIT, OUT_OF_STOCK, STALE_CART, CART_BUSY, NOT_FOUND or PACKAGE_INVALID.
  final String? outcome;

  bool get done => status == 'DONE';
}

/// /api/pos-link: the Mobile ↔ Desktop POS link. The login token travels only in the Authorization
/// header (ApiHttp); nothing here logs or stores it.
class PosLinkClient {
  PosLinkClient(this._http);

  final ApiHttp _http;

  // desktop
  Future<PairingCode> createPairing() async =>
      PairingCode.fromJson(await _http.post('/pos-link/pairings') as Map<String, dynamic>);

  Future<DesktopPollResult> desktopPoll(String pairingId, {required String cartId, required bool accepting}) async =>
      DesktopPollResult.fromJson(
        await _http.post('/pos-link/desktop/poll', {
              'pairingId': pairingId,
              'cartId': cartId,
              'accepting': accepting,
            })
            as Map<String, dynamic>,
      );

  Future<void> desktopAck(String pairingId, Map<String, String> outcomes) => _http.post('/pos-link/desktop/ack', {
    'pairingId': pairingId,
    'results': [
      for (final e in outcomes.entries) {'clientItemId': e.key, 'outcome': e.value},
    ],
  });

  // phone
  Future<LinkState> pair(String code) async =>
      LinkState.fromJson(await _http.post('/pos-link/pair', {'code': code}) as Map<String, dynamic>);

  Future<LinkState> phoneState(String pairingId) async => LinkState.fromJson(
    await _http.get('/pos-link/phone/state?pairingId=${Uri.encodeQueryComponent(pairingId)}')
        as Map<String, dynamic>,
  );

  Future<TransferView> send({
    required String pairingId,
    required String clientItemId,
    required String cartId,
    required String productId,
    required int quantity,
    int? packageId,
  }) async => TransferView.fromJson(
    await _http.post('/pos-link/phone/transfers', {
          'pairingId': pairingId,
          'clientItemId': clientItemId,
          'cartId': cartId,
          'productId': int.parse(productId),
          'packageId': packageId,
          'quantity': quantity,
        })
        as Map<String, dynamic>,
  );

  Future<TransferView> transferStatus(String pairingId, String clientItemId) async => TransferView.fromJson(
    await _http.get(
          '/pos-link/phone/transfers/${Uri.encodeComponent(clientItemId)}'
          '?pairingId=${Uri.encodeQueryComponent(pairingId)}',
        )
        as Map<String, dynamic>,
  );

  // either side
  Future<void> disconnect(String pairingId) => _http.delete('/pos-link/pairings/${Uri.encodeComponent(pairingId)}');
}
