import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/product.dart';
import '../models/product_package.dart';
import '../services/pos_link_client.dart';
import 'pos_cart.dart';

/// Where the desktop's mobile connection stands.
enum DesktopLinkStatus { off, creating, waiting, connected, closed }

/// One product the phone sent, as the desktop handled it (shown to the cashier).
class PhoneItemEvent {
  const PhoneItemEvent({required this.productName, required this.quantity, required this.outcome});

  final String productName;
  final int quantity;
  final PhoneItemOutcome outcome;
}

/// The desktop POS side of the Mobile ↔ Desktop link (Android companion).
///
/// Shows a pairing code, then asks the server about every [pollEvery] for products the paired phone
/// sent to THIS invoice ([PosCart.cartId]). Each product is loaded again from the backend (real price
/// and stock, never the phone's), added with the POS cart's own rules ([PosCart.applyPhoneItem]), the
/// invoice is stored, and only then is the result acknowledged. Acknowledgements that do not get
/// through are sent again on the next round, so the phone learns the real outcome; an item delivered
/// twice is recognised by its client id and never added twice.
class DesktopPosLink extends ChangeNotifier {
  DesktopPosLink({
    required this.api,
    required this.cart,
    required this.loadProduct,
    required this.loadPackage,
    this.pollEvery = const Duration(milliseconds: 1500),
    this.autoPoll = true,
  });

  final PosLinkClient api;
  final PosCart cart;

  /// The product as stored now (GET /api/products/{id}); null when it no longer exists.
  final Future<Product?> Function(String productId) loadProduct;

  /// The package as stored now; null when it does not exist.
  final Future<ProductPackage?> Function(int packageId) loadPackage;

  final Duration pollEvery;

  /// Tests drive [pollOnce] themselves.
  final bool autoPoll;

  DesktopLinkStatus _status = DesktopLinkStatus.off;
  DesktopLinkStatus get status => _status;

  PairingCode? _code;
  PairingCode? get code => _code;

  DateTime? _expiresAt;
  DateTime? get expiresAt => _expiresAt;

  String? _closeReason;

  /// Why the link ended: EXPIRED, LOGGED_OUT, PHONE_DISCONNECTED, DESKTOP_GONE, SERVER_RESTARTED, …
  String? get closeReason => _closeReason;

  /// True while the server cannot be reached (the link may still be alive).
  bool _unreachable = false;
  bool get unreachable => _unreachable;

  /// The last error when starting a pairing failed.
  ApiException? _startError;
  ApiException? get startError => _startError;

  final List<PhoneItemEvent> _events = [];

  /// The latest products from the phone (newest last, at most 20).
  List<PhoneItemEvent> get events => List.unmodifiable(_events);

  /// Called for every product the phone sent (the POS page shows a message).
  void Function(PhoneItemEvent event)? onItem;

  /// Results not yet acknowledged to the server: client item id → outcome name. Bounded.
  final Map<String, String> _unacked = {};
  static const _maxUnacked = 200;

  Timer? _timer;
  Future<void>? _inflight;
  bool _disposed = false;
  int _generation = 0;

  bool get isActive => _status == DesktopLinkStatus.waiting || _status == DesktopLinkStatus.connected;

  /// Shows a new pairing code (a code already shown or a link already open is replaced by the server).
  Future<void> start() async {
    if (_status == DesktopLinkStatus.creating) return;
    final gen = ++_generation;
    _set(DesktopLinkStatus.creating);
    _startError = null;
    _closeReason = null;
    try {
      final c = await api.createPairing();
      if (_disposed || gen != _generation) return;
      _code = c;
      _expiresAt = DateTime.now().add(Duration(seconds: c.expiresInSeconds));
      _unreachable = false;
      _set(DesktopLinkStatus.waiting);
      _startTimer();
      unawaited(pollOnce());
    } on ApiException catch (e) {
      if (_disposed || gen != _generation) return;
      _startError = e;
      _set(DesktopLinkStatus.off);
    }
  }

  /// Ends the link from the desktop side.
  Future<void> disconnect() async {
    final c = _code;
    _generation++;
    _stopTimer();
    _code = null;
    _closeReason = null;
    _set(DesktopLinkStatus.off);
    if (c != null) {
      try {
        await api.disconnect(c.pairingId);
      } on ApiException {
        // the server ends it anyway when this desktop stops asking (or at logout)
      }
    }
  }

  void _startTimer() {
    _stopTimer();
    if (!autoPoll) return;
    _timer = Timer.periodic(pollEvery, (_) => pollOnce());
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  /// One round: send pending acknowledgements, report the invoice, handle delivered items.
  /// A round already running is joined, never run twice at once.
  @visibleForTesting
  Future<void> pollOnce() {
    final running = _inflight;
    if (running != null) return running;
    final c = _code;
    if (c == null || _disposed || !isActive) return Future.value();
    final f = _round(c).whenComplete(() => _inflight = null);
    _inflight = f;
    return f;
  }

  Future<void> _round(PairingCode c) async {
    final gen = _generation;
    try {
      await _flushAcks(c.pairingId);
      final r = await api.desktopPoll(c.pairingId, cartId: cart.cartId, accepting: cart.acceptsPhoneItems);
      if (_disposed || gen != _generation) return;
      _unreachable = false;
      for (final item in r.items) {
        final outcome = await _handle(item);
        if (_disposed || gen != _generation) return;
        if (_unacked.length >= _maxUnacked) _unacked.remove(_unacked.keys.first);
        _unacked[item.clientItemId] = outcome.wire;
      }
      if (r.items.isNotEmpty) {
        await cart.persistNow(); // stored with the invoice before the phone is told "added"
        await _flushAcks(c.pairingId);
      }
      if (r.state == 'CLOSED') {
        _closed(r.closeReason ?? 'CLOSED');
      } else if (r.state == 'CONNECTED') {
        _set(DesktopLinkStatus.connected);
      } else {
        notifyListeners();
      }
    } on ApiException catch (e) {
      if (_disposed || gen != _generation) return;
      if (e.isNetworkError) {
        _unreachable = true;
        notifyListeners();
      } else if (e.code == 'PAIRING_NOT_FOUND') {
        // the server restarted (links live in its memory only)
        _closed('SERVER_RESTARTED');
      } else if (e.code == 'NOT_LINK_MEMBER') {
        _closed('SESSION_ENDED');
      }
    }
  }

  Future<PhoneItemOutcome> _handle(DeliveredItem item) async {
    final seen = cart.phoneItemOutcome(item.clientItemId);
    if (seen != null) return seen; // delivered again: never added twice
    if (item.cartId != cart.cartId) return PhoneItemOutcome.staleCart;
    if (!cart.acceptsPhoneItems) return PhoneItemOutcome.cartBusy;
    Product? product;
    ProductPackage? package;
    try {
      product = await loadProduct(item.productId);
      if (product != null && item.packageId != null) package = await loadPackage(item.packageId!);
    } on ApiException catch (e) {
      if (e.isNetworkError) rethrow; // not acknowledged: delivered again on the next round
      product = null;
    }
    // checked again at the moment of adding (the invoice may have changed while loading)
    final outcome = cart.applyPhoneItem(
      clientItemId: item.clientItemId,
      cartId: item.cartId,
      product: product,
      quantity: item.quantity,
      packageId: item.packageId,
      package: package,
    );
    final name = product == null
        ? '#${item.productId}'
        : (package == null ? product.name : '${product.name} · ${package.name}');
    final event = PhoneItemEvent(productName: name, quantity: item.quantity, outcome: outcome);
    if (_events.length >= 20) _events.removeAt(0);
    _events.add(event);
    onItem?.call(event);
    return outcome;
  }

  Future<void> _flushAcks(String pairingId) async {
    if (_unacked.isEmpty) return;
    final batch = Map<String, String>.from(_unacked);
    await api.desktopAck(pairingId, batch);
    for (final k in batch.keys) {
      _unacked.remove(k);
    }
  }

  void _closed(String reason) {
    _stopTimer();
    _closeReason = reason;
    _set(DesktopLinkStatus.closed);
  }

  void _set(DesktopLinkStatus s) {
    _status = s;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _stopTimer();
    final c = _code;
    if (c != null && isActive) {
      // best effort; logout ends it on the server anyway
      api.disconnect(c.pairingId).catchError((_) {});
    }
    super.dispose();
  }
}
