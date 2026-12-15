import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/product.dart';
import '../services/pos_link_client.dart';
import '../services/purchase_api_client.dart' show newClientId;

/// Where the phone's connection to a desktop POS stands.
enum PhoneLinkStatus { none, pairing, connected, closed }

/// What happened to one product sent to the desktop.
enum SendKind {
  /// On the desktop invoice.
  added,

  /// The desktop answered and did not add it ([SendResult.code] = the outcome, e.g. STOCK_LIMIT).
  refused,

  /// The server refused before anything was queued ([SendResult.code], e.g. STALE_CART, CART_BUSY).
  rejected,

  /// Sent, but the desktop has not confirmed in time: check the desktop before sending again.
  unconfirmed,

  /// The connection to the desktop ended (re-pair; check the desktop).
  connectionLost,

  /// Not connected to a desktop POS.
  notPaired,
}

class SendResult {
  const SendResult(this.kind, {this.code, this.clientItemId, this.cartId});

  final SendKind kind;
  final String? code;

  /// The desktop invoice this send was bound to (null when nothing was sent).
  final String? cartId;

  /// The id this product was sent with: a retry with the same id can never add it twice.
  final String? clientItemId;
}

/// The phone side of the Mobile ↔ Desktop link (Android companion).
///
/// Pairs with the desktop POS of the same account by its QR code, keeps the desktop's state fresh (open
/// invoice id, accepting, online) and sends confirmed products to exactly the invoice the cashier
/// confirmed them for ([send]'s `cartId`, taken when the confirmation screen opened). Network retries reuse the same client item id, so a product is never
/// added twice; when the desktop does not confirm, the cashier is told to check the desktop instead of
/// being told it failed.
class PhoneLink extends ChangeNotifier {
  PhoneLink(
    this.api, {
    this.refreshEvery = const Duration(seconds: 3),
    this.statusEvery = const Duration(milliseconds: 700),
    this.confirmWithin = const Duration(seconds: 20),
    this.autoRefresh = true,
  });

  final PosLinkClient api;
  final Duration refreshEvery;
  final Duration statusEvery;
  final Duration confirmWithin;
  final bool autoRefresh;

  PhoneLinkStatus _status = PhoneLinkStatus.none;
  PhoneLinkStatus get status => _status;

  LinkState? _state;

  /// The desktop's latest state (open invoice, accepting, online); null when not paired.
  LinkState? get state => _state;

  String? _closeReason;
  String? get closeReason => _closeReason;

  bool _unreachable = false;

  /// True while the server cannot be reached (shown as "retrying").
  bool get unreachable => _unreachable;

  Timer? _timer;
  bool _disposed = false;

  bool get isConnected => _status == PhoneLinkStatus.connected;

  /// Sends the scanned pairing code. Returns null when connected, else the server's error code
  /// (PAIRING_EXPIRED, PAIRING_USED, PAIRING_INVALID, DIFFERENT_ACCOUNT, …) or NETWORK_ERROR.
  Future<String?> pair(String code) async {
    if (!isPairingCode(code)) return 'NOT_A_PAIRING_CODE';
    final previous = _status;
    _set(PhoneLinkStatus.pairing);
    try {
      final s = await api.pair(code);
      _state = s;
      _closeReason = null;
      _unreachable = false;
      _set(PhoneLinkStatus.connected);
      _startTimer();
      return null;
    } on ApiException catch (e) {
      _set(
        previous == PhoneLinkStatus.connected
            ? PhoneLinkStatus.connected
            : PhoneLinkStatus.none,
      );
      return e.code ?? 'ERROR';
    }
  }

  /// Asks the server for the desktop's state now.
  Future<void> refresh() async {
    final id = _state?.pairingId;
    if (id == null || !isConnected) return;
    try {
      final s = await api.phoneState(id);
      if (_disposed) return;
      _state = s;
      _unreachable = false;
      if (s.state == 'CLOSED') {
        _closed(s.closeReason);
      } else {
        notifyListeners();
      }
    } on ApiException catch (e) {
      if (_disposed) return;
      if (e.isNetworkError) {
        _unreachable = true;
        notifyListeners();
      } else if (e.code == 'LINK_CLOSED' ||
          e.code == 'PAIRING_NOT_FOUND' ||
          e.code == 'NOT_LINK_MEMBER') {
        _closed(e.code == 'PAIRING_NOT_FOUND' ? 'SERVER_RESTARTED' : null);
      }
    }
  }

  /// Sends [quantity] of [product] to the desktop invoice [cartId] (the invoice that was open when the
  /// cashier opened the confirmation; null = the invoice open now). If the desktop has moved to another
  /// invoice since, nothing is sent: the result is STALE_CART and the item is never redirected. Pass
  /// [clientItemId] to retry the same send (never added twice).
  Future<SendResult> send(
    Product product,
    int quantity, {
    String? clientItemId,
    String? cartId,
  }) async {
    if (!isConnected || _state == null) {
      return const SendResult(SendKind.notPaired);
    }
    await refresh();
    final s = _state;
    if (!isConnected || s == null) {
      return const SendResult(SendKind.connectionLost);
    }
    // A retry of an unconfirmed item goes straight to the server, which answers from the item it
    // already has (it may have been added): local "busy" or "changed" guesses could hide that.
    final retry = clientItemId != null && cartId != null;
    if (!retry) {
      if (!s.desktopOnline) {
        return const SendResult(SendKind.rejected, code: 'DESKTOP_OFFLINE');
      }
      if (!s.accepting || s.cartId == null) {
        return const SendResult(SendKind.rejected, code: 'CART_BUSY');
      }
      if (cartId != null && cartId != s.cartId) {
        return SendResult(
          SendKind.rejected,
          code: 'STALE_CART',
          cartId: cartId,
        );
      }
    }
    final cart = retry ? cartId : s.cartId!;
    final id = clientItemId ?? 'm-${newClientId()}';
    // 1. queue it (network failures: the SAME id again; the server keeps one item per id)
    TransferView? view;
    for (var attempt = 0; attempt < 3 && view == null; attempt++) {
      try {
        view = await api.send(
          pairingId: s.pairingId,
          clientItemId: id,
          cartId: cart,
          productId: product.id,
          quantity: quantity,
        );
      } on ApiException catch (e) {
        if (e.code == 'LINK_CLOSED' || e.code == 'PAIRING_NOT_FOUND') {
          _closed(e.code == 'PAIRING_NOT_FOUND' ? 'SERVER_RESTARTED' : null);
          return SendResult(
            SendKind.connectionLost,
            clientItemId: id,
            cartId: cart,
          );
        }
        if (!e.isNetworkError) {
          return SendResult(
            SendKind.rejected,
            code: e.code,
            clientItemId: id,
            cartId: cart,
          );
        }
        if (attempt == 2) {
          return SendResult(
            SendKind.unconfirmed,
            clientItemId: id,
            cartId: cart,
          );
        }
        await Future<void>.delayed(statusEvery);
      }
    }
    // 2. wait for the desktop's answer
    final until = DateTime.now().add(confirmWithin);
    while (true) {
      final v = view!;
      if (v.done) {
        return v.outcome == 'ADDED'
            ? SendResult(SendKind.added, clientItemId: id, cartId: cart)
            : SendResult(
                SendKind.refused,
                code: v.outcome,
                clientItemId: id,
                cartId: cart,
              );
      }
      if (DateTime.now().isAfter(until) || _disposed) {
        return SendResult(SendKind.unconfirmed, clientItemId: id, cartId: cart);
      }
      await Future<void>.delayed(statusEvery);
      try {
        view = await api.transferStatus(s.pairingId, id);
      } on ApiException catch (e) {
        if (e.code == 'PAIRING_NOT_FOUND') {
          _closed('SERVER_RESTARTED');
          return SendResult(
            SendKind.connectionLost,
            clientItemId: id,
            cartId: cart,
          );
        }
        // network: keep the last view and try again until the time is up
      }
    }
  }

  /// Ends the link (also used at logout).
  Future<void> disconnect() async {
    final id = _state?.pairingId;
    _stopTimer();
    _state = null;
    _closeReason = null;
    _set(PhoneLinkStatus.none);
    if (id != null) {
      try {
        await api.disconnect(id);
      } on ApiException {
        // logout ends it on the server anyway
      }
    }
  }

  /// The app went to the background: no polling. Back in front: polling again and fresh state.
  void pause() => _stopTimer();

  void resume() {
    if (!isConnected) return;
    _startTimer();
    unawaited(refresh());
  }

  void _startTimer() {
    _stopTimer();
    if (!autoRefresh) return;
    _timer = Timer.periodic(refreshEvery, (_) => refresh());
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  void _closed(String? reason) {
    _stopTimer();
    _closeReason = reason ?? _state?.closeReason;
    _set(PhoneLinkStatus.closed);
  }

  void _set(PhoneLinkStatus s) {
    _status = s;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _stopTimer();
    super.dispose();
  }
}
