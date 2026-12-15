import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../models/product.dart';
import '../models/product_package.dart';
import '../models/sale.dart';
import '../services/purchase_api_client.dart' show newClientId;
import '../services/sales_api_client.dart';
import 'cart_storage.dart';

/// One product on the current invoice: pieces, or packages (carton / box) of it.
class CartLine {
  CartLine(this.product, this.quantity, {this.package});

  Product product;
  int quantity;

  /// Null = pieces; otherwise [quantity] counts packages (feature 6).
  final ProductPackage? package;

  /// Identifies the line: the product id for pieces (as before), "productId@packageId" for a package.
  String get key => keyFor(product.id, package);

  static String keyFor(String productId, ProductPackage? package) =>
      package == null ? productId : '$productId@${package.packageId}';

  /// Pieces this line takes from stock.
  int get pieces => quantity * (package?.unitsPerPackage ?? 1);

  String get displayName => package == null ? product.name : '${product.name} · ${package!.name}';

  int get unitCents => _cents(package?.price ?? product.price);
  int get lineCents => unitCents * quantity;
  double get lineTotal => lineCents / 100;
}

int _cents(double value) => (value * 100).round();

/// Why an item could not be added. [locked]: a checkout is being sent or its outcome is not known yet.
enum AddResult { added, outOfStock, stockLimit, locked }

/// The desktop's result for one product sent from the paired phone (Android companion). The names
/// are the backend's (`PosLinkService.Outcome`).
enum PhoneItemOutcome {
  added('ADDED'),
  stockLimit('STOCK_LIMIT'),
  outOfStock('OUT_OF_STOCK'),
  staleCart('STALE_CART'),
  cartBusy('CART_BUSY'),
  notFound('NOT_FOUND'),
  packageInvalid('PACKAGE_INVALID');

  const PhoneItemOutcome(this.wire);
  final String wire;

  static PhoneItemOutcome? fromWire(Object? w) {
    for (final o in values) {
      if (o.wire == w) return o;
    }
    return null;
  }
}

/// A new invoice id (cart generation): every new invoice gets a fresh one, so an item the phone meant
/// for an earlier invoice can never land on a later one.
String newCartId() => 'cart-${newClientId()}';

/// A checkout that was sent (Offline & Sync M1): its request id and the EXACT body sent. While it
/// exists the invoice cannot change. [uncertain]: no answer came back (network error, timeout, page
/// reload) — the sale MAY be recorded; only a retry of this same body (which the backend completes at
/// most once) or an explicit discard ends it. It is never reported as failed.
class PendingCheckout {
  const PendingCheckout(this.requestId, this.body, {this.uncertain = false});

  final String requestId;
  final Map<String, dynamic> body;
  final bool uncertain;

  PendingCheckout asUncertain() => PendingCheckout(requestId, body, uncertain: true);

  Map<String, dynamic> toJson() => {'requestId': requestId, 'body': body};

  /// A checkout read back after a reload: whatever happened to it is unknown, so it is uncertain.
  static PendingCheckout? fromJson(Object? j) {
    if (j is! Map) return null;
    final id = j['requestId'], body = j['body'];
    if (id is! String || body is! Map) return null;
    return PendingCheckout(id, Map<String, dynamic>.from(body), uncertain: true);
  }
}

/// What was restored after a reload, shown once by the POS screen.
class RestoredCart {
  const RestoredCart({required this.lines, required this.missing, required this.uncertain});
  final int lines;
  final List<String> missing;
  final bool uncertain;
}

/// The invoice the cashier is building on the POS screen (Figure 3.2).
///
/// It lives in the app until it is suspended or completed; then the backend
/// saves it. The totals shown here follow the same rules as the backend
/// (subtotal → discount → tax → total, rounded to 2 decimals), but the
/// backend recalculates everything from database prices and decides.
class PosCart extends ChangeNotifier {
  PosCart({this.storage});

  /// Offline & Sync M1: where the unfinished invoice survives a browser refresh (null = nowhere).
  final CartStorage? storage;

  final List<CartLine> _lines = [];

  PendingCheckout? _pending;

  // ── Invoice id for the paired phone (Android companion) ─────────────────

  String _cartId = newCartId();

  /// The id of THIS invoice. A new id for every new invoice: completed, cancelled (cleared),
  /// suspended (reset), a suspended invoice resumed, an uncertain checkout discarded. The same id after
  /// an app restart restores the same unfinished invoice.
  String get cartId => _cartId;

  /// Phone items already handled for this invoice: client item id → outcome. A second delivery of the
  /// same item (lost acknowledgement) returns the first outcome and adds nothing. Bounded.
  final Map<String, PhoneItemOutcome> _phoneItems = {};
  static const _maxPhoneItems = 200;

  int _phoneHolds = 0;

  /// True when an item from the phone may be added now: no checkout in flight or uncertain, and no
  /// payment dialog / suspend request open ([holdPhoneItems]).
  bool get acceptsPhoneItems => !isLocked && _phoneHolds == 0;

  /// Stops phone items from being added (payment dialog, suspend request); call the returned function
  /// to release. Releasing twice is harmless.
  VoidCallback holdPhoneItems() {
    _phoneHolds++;
    var released = false;
    return () {
      if (released) return;
      released = true;
      _phoneHolds--;
    };
  }

  /// The outcome already recorded for a phone item on this invoice, or null.
  PhoneItemOutcome? phoneItemOutcome(String clientItemId) => _phoneItems[clientItemId];

  void _newInvoiceId() {
    _cartId = newCartId();
    _phoneItems.clear();
  }

  /// Adds [quantity] of a product sent from the paired phone to THIS invoice, with the same stock rules
  /// as the POS buttons (pieces of all lines of the product never above its stock), all or nothing.
  /// Prices are never taken from the phone: the line uses [product] as loaded from the backend, and the
  /// backend recalculates every price at checkout. Nothing is added when [cartId] is not this invoice,
  /// while [acceptsPhoneItems] is false, or when [clientItemId] was handled already (its first outcome
  /// is returned).
  PhoneItemOutcome applyPhoneItem({
    required String clientItemId,
    required String cartId,
    required Product? product,
    required int quantity,
    int? packageId,
    ProductPackage? package,
  }) {
    final seen = _phoneItems[clientItemId];
    if (seen != null) return seen;
    if (cartId != _cartId) return PhoneItemOutcome.staleCart;
    if (!acceptsPhoneItems) return PhoneItemOutcome.cartBusy;
    PhoneItemOutcome outcome;
    if (product == null) {
      outcome = PhoneItemOutcome.notFound;
    } else if (packageId != null &&
        (package == null || !package.active || package.packageId != packageId || package.productId != product.id)) {
      outcome = PhoneItemOutcome.packageInvalid;
    } else if (quantity < 1 || quantity > 99) {
      outcome = PhoneItemOutcome.stockLimit;
    } else if (product.quantity <= 0) {
      outcome = PhoneItemOutcome.outOfStock;
    } else {
      final pkg = packageId == null ? null : package;
      final units = (pkg?.unitsPerPackage ?? 1) * quantity;
      if (piecesOf(product.id) + units > product.quantity) {
        outcome = PhoneItemOutcome.stockLimit;
      } else {
        final line = lineFor(CartLine.keyFor(product.id, pkg));
        if (line == null) {
          _lines.add(CartLine(product, quantity, package: pkg));
        } else {
          line.product = product;
          line.quantity += quantity;
        }
        outcome = PhoneItemOutcome.added;
      }
    }
    if (_phoneItems.length >= _maxPhoneItems) _phoneItems.remove(_phoneItems.keys.first);
    _phoneItems[clientItemId] = outcome;
    notifyListeners(); // also stores the handled id with the invoice
    return outcome;
  }

  /// The checkout being sent, or whose outcome is not known; null when none.
  PendingCheckout? get pendingCheckout => _pending;

  /// True while a checkout is in flight or uncertain: the invoice cannot be changed.
  bool get isLocked => _pending != null;

  /// True when a checkout got no answer: the sale may already be recorded.
  bool get checkoutUncertain => _pending?.uncertain == true;

  RestoredCart? _restored;

  /// What was restored after a reload — returned once, then null.
  RestoredCart? takeRestored() {
    final r = _restored;
    _restored = null;
    return r;
  }

  /// Store settings, loaded from GET /api/store.
  double taxRate = 16;
  double maxDiscountPercent = 10;

  DiscountType _discountType = DiscountType.amount;
  double _discountValue = 0;
  PaymentMethod _paymentMethod = PaymentMethod.cash;

  /// Set while working on a resumed suspended invoice.
  int? _resumedSaleId;
  String? _resumedInvoiceNumber;

  /// The resumed invoice as it was loaded (= as saved on the server), to know
  /// whether the cashier has changed it since: product id → quantity, and the
  /// discount.
  Map<String, int>? _savedLines;
  DiscountType _savedDiscountType = DiscountType.amount;
  double _savedDiscountValue = 0;

  List<CartLine> get lines => List.unmodifiable(_lines);
  bool get isEmpty => _lines.isEmpty;
  int get lineCount => _lines.length;
  int get unitCount => _lines.fold(0, (sum, l) => sum + l.quantity);

  /// Package data known to the POS (to resume suspended invoices with cartons).
  List<ProductPackage> packages = const [];

  DiscountType get discountType => _discountType;
  double get discountValue => _discountValue;
  PaymentMethod get paymentMethod => _paymentMethod;
  int? get resumedSaleId => _resumedSaleId;
  String? get invoiceNumber => _resumedInvoiceNumber;

  /// True when the resumed invoice was changed after it was loaded (products,
  /// quantities or discount) and the change is not saved yet. The payment
  /// method is not saved with a suspended invoice, so it does not count.
  bool get hasUnsavedChanges {
    final saved = _savedLines;
    if (_resumedSaleId == null || saved == null) return false;
    final sameDiscount =
        _discountValue == _savedDiscountValue &&
        (_discountValue == 0 || _discountType == _savedDiscountType);
    if (!sameDiscount || saved.length != _lines.length) return true;
    for (final l in _lines) {
      if (saved[l.key] != l.quantity) return true;
    }
    return false;
  }

  // ── Totals (in cents to avoid floating-point errors) ────────────────────

  int get _subtotalCents => _lines.fold(0, (sum, l) => sum + l.lineCents);

  int get _discountCents {
    if (_discountValue <= 0) return 0;
    final d = _discountType == DiscountType.percent
        ? (_subtotalCents * _discountValue / 100).round()
        : _cents(_discountValue);
    return d > _subtotalCents ? _subtotalCents : d;
  }

  int get _taxCents =>
      ((_subtotalCents - _discountCents) * taxRate / 100).round();

  double get subtotal => _subtotalCents / 100;
  double get discount => _discountCents / 100;
  double get tax => _taxCents / 100;
  double get total => (_subtotalCents - _discountCents + _taxCents) / 100;

  /// The invoice total in cents (agorot): exact, for the cash change.
  int get totalCents => _subtotalCents - _discountCents + _taxCents;

  /// D4: the store's cash rounding step in agorot (0 = none). Display only: the backend rounds.
  int cashRoundingMinor = 0;

  /// Cash rounding of this invoice (0 unless paying cash in a store that rounds).
  int get roundingCents {
    final step = cashRoundingMinor;
    if (_paymentMethod != PaymentMethod.cash || step <= 0) return 0;
    final t = totalCents, r = t % step, q = t ~/ step;
    return (2 * r >= step ? q + 1 : q) * step - t;
  }

  /// What the customer pays: total + cash rounding.
  int get amountDueCents => totalCents + roundingCents;

  /// Highest discount amount allowed for the current subtotal.
  double get maxDiscountAmount =>
      (_subtotalCents * maxDiscountPercent / 100).floor() / 100;

  // ── Editing ─────────────────────────────────────────────────────────────

  /// The line with this key: the product id (pieces) or "productId@packageId".
  CartLine? lineFor(String key) {
    for (final l in _lines) {
      if (l.key == key) return l;
    }
    return null;
  }

  /// Pieces of a product already on the invoice (all its lines).
  int piecesOf(String productId) => _lines
      .where((l) => l.product.id == productId)
      .fold(0, (sum, l) => sum + l.pieces);

  /// Adds one piece of [product] — or one [package] of it — never more than its stock in pieces.
  AddResult add(Product product, {ProductPackage? package}) {
    if (isLocked) return AddResult.locked;
    if (product.quantity <= 0) return AddResult.outOfStock;
    final units = package?.unitsPerPackage ?? 1;
    if (piecesOf(product.id) + units > product.quantity) return AddResult.stockLimit;
    final line = lineFor(CartLine.keyFor(product.id, package));
    if (line == null) {
      _lines.add(CartLine(product, 1, package: package));
    } else {
      line.quantity++;
    }
    notifyListeners();
    return AddResult.added;
  }

  AddResult increment(String key) {
    if (isLocked) return AddResult.locked;
    final line = lineFor(key);
    if (line == null) return AddResult.outOfStock;
    final units = line.package?.unitsPerPackage ?? 1;
    if (piecesOf(line.product.id) + units > line.product.quantity) return AddResult.stockLimit;
    line.quantity++;
    notifyListeners();
    return AddResult.added;
  }

  /// One unit less; the line disappears at zero.
  void decrement(String key) {
    if (isLocked) return;
    final line = lineFor(key);
    if (line == null) return;
    if (line.quantity <= 1) {
      _lines.remove(line);
    } else {
      line.quantity--;
    }
    notifyListeners();
  }

  /// Removes a single line from the invoice (SR7).
  void remove(String key) {
    if (isLocked) return;
    _lines.removeWhere((l) => l.key == key);
    notifyListeners();
  }

  /// Empties the lines but keeps working on the same (resumed) invoice.
  void clearLines() {
    if (isLocked) return;
    _lines.clear();
    _discountValue = 0;
    _newInvoiceId(); // a cancelled invoice: items the phone meant for it are refused
    notifyListeners();
  }

  /// Starts a fresh invoice: no lines, no discount, cash, not resumed. Does nothing while a checkout
  /// is pending ([isLocked]); see [checkoutCompleted] and [discardUncertainCheckout].
  void reset() {
    if (isLocked) return;
    _clear();
  }

  void _clear() {
    _newInvoiceId();
    _pending = null;
    _lines.clear();
    _discountValue = 0;
    _discountType = DiscountType.amount;
    _paymentMethod = PaymentMethod.cash;
    _resumedSaleId = null;
    _resumedInvoiceNumber = null;
    _savedLines = null;
    notifyListeners();
  }

  /// Sets the invoice discount. Returns false (and changes nothing) when it is
  /// negative or above the store's maximum.
  bool setDiscount(DiscountType type, double value) {
    if (isLocked || value < 0) return false;
    final amountCents = type == DiscountType.percent
        ? (_subtotalCents * value / 100).round()
        : _cents(value);
    if (amountCents > (_subtotalCents * maxDiscountPercent / 100).round()) {
      return false;
    }
    _discountType = type;
    _discountValue = value;
    notifyListeners();
    return true;
  }

  /// Uses the store's tax rate and maximum discount (from GET /api/store).
  void applyStoreSettings({
    required double taxRate,
    required double maxDiscountPercent,
    int? cashRoundingMinor,
  }) {
    this.taxRate = taxRate;
    this.maxDiscountPercent = maxDiscountPercent;
    if (cashRoundingMinor != null) this.cashRoundingMinor = cashRoundingMinor;
    notifyListeners();
  }

  void setPaymentMethod(PaymentMethod method) {
    if (isLocked) return;
    _paymentMethod = method;
    notifyListeners();
  }

  /// Keeps the lines in step with the latest product data (price, stock).
  void refreshProducts(List<Product> products) {
    final byId = {for (final p in products) p.id: p};
    for (final l in _lines) {
      final p = byId[l.product.id];
      if (p != null) l.product = p;
    }
    notifyListeners();
  }

  /// Loads a suspended invoice. Lines use the products' CURRENT data; lines
  /// whose product no longer exists are skipped and returned.
  List<String> resume(
    Sale sale,
    List<Product> products, {
    List<ProductPackage> packages = const [],
  }) {
    if (isLocked) return const [];
    final byId = {for (final p in products) p.id: p};
    final pkgById = {for (final p in packages) p.packageId: p};
    _lines.clear();
    final missing = <String>[];
    for (final item in sale.items) {
      final p = item.productId == null ? null : byId['${item.productId}'];
      final pkg = item.packageId == null ? null : pkgById[item.packageId];
      if (p == null || (item.packageId != null && (pkg == null || !pkg.active))) {
        missing.add(item.packageName == null ? item.productName : '${item.productName} · ${item.packageName}');
      } else {
        _lines.add(CartLine(p, item.quantity, package: pkg));
      }
    }
    _resumedSaleId = sale.saleId;
    _resumedInvoiceNumber = sale.invoiceNumber;
    _discountType = DiscountType.amount;
    _discountValue = sale.discount;
    _savedLines = {for (final l in _lines) l.key: l.quantity};
    _savedDiscountType = _discountType;
    _savedDiscountValue = _discountValue;
    _newInvoiceId(); // the resumed invoice is another invoice than the one open before
    notifyListeners();
    return missing;
  }

  // ── Checkout lifecycle (Offline & Sync M1) ───────────────────────────────

  /// A checkout is about to be sent with this id and body: the invoice is locked from now on.
  void beginCheckout(String requestId, Map<String, dynamic> body) {
    _pending = PendingCheckout(requestId, Map<String, dynamic>.from(body));
    notifyListeners();
  }

  /// The backend completed the sale (first time or as a replay): a fresh invoice.
  void checkoutCompleted() {
    _clear();
  }

  /// The backend answered with a refusal (nothing was recorded): the invoice can be changed again.
  void checkoutRefused() {
    if (_pending == null) return;
    _pending = null;
    notifyListeners();
  }

  /// No answer came back: the sale may be recorded. Kept until a retry answers or an explicit discard.
  void checkoutUnanswered() {
    final p = _pending;
    if (p == null) return;
    _pending = p.asUncertain();
    notifyListeners();
  }

  /// The cashier chose to drop an uncertain checkout (after being warned it may be recorded).
  void discardUncertainCheckout() {
    _clear();
  }

  // ── Keeping the invoice across a browser refresh ─────────────────────────

  Future<void> _saving = Future.value();

  /// Nothing is written before the saved invoice was read back: otherwise an early change (e.g. the
  /// store settings arriving before the products) would store the still-empty cart over it.
  bool _restoreAttempted = false;

  @override
  void notifyListeners() {
    super.notifyListeners();
    _queueSave();
  }

  void _queueSave() {
    final st = storage;
    if (st == null || !_restoreAttempted) return;
    final snapshot = (_lines.isEmpty && _pending == null && _resumedSaleId == null)
        ? null
        : jsonEncode(toStorageJson());
    // one write after another, in order; a failing write never breaks the POS
    _saving = _saving.then((_) => snapshot == null ? st.clear() : st.write(snapshot)).catchError((_) {});
  }

  /// Waits until everything changed so far is stored (before a checkout request leaves).
  Future<void> persistNow() => _saving;

  /// The invoice as stored: no prices (they come from the backend), no login data.
  Map<String, dynamic> toStorageJson() => {
    'v': 1,
    'lines': [
      for (final l in _lines)
        {
          'productId': l.product.id,
          'quantity': l.quantity,
          if (l.package != null)
            'package': {
              'packageId': l.package!.packageId,
              'productId': l.package!.productId,
              'name': l.package!.name,
              'unitsPerPackage': l.package!.unitsPerPackage,
              'price': l.package!.price,
              'active': l.package!.active,
            },
        },
    ],
    'discountType': _discountType.name,
    'discountValue': _discountValue,
    'paymentMethod': _paymentMethod.name,
    'resumedSaleId': _resumedSaleId,
    'resumedInvoiceNumber': _resumedInvoiceNumber,
    if (_pending != null) 'pending': _pending!.toJson(),
    'cartId': _cartId,
    if (_phoneItems.isNotEmpty) 'phoneItems': {for (final e in _phoneItems.entries) e.key: e.value.wire},
  };

  /// Restores the invoice saved before a reload, with the products' CURRENT data. Only into an empty,
  /// unlocked cart. Lines whose product is gone are listed in [RestoredCart.missing].
  Future<void> restoreSaved(List<Product> products) async {
    final st = storage;
    if (st == null || _restoreAttempted) return;
    try {
      await _restore(st, products);
    } finally {
      _restoreAttempted = true;
      _queueSave(); // from now on the cart is stored as it is
    }
  }

  Future<void> _restore(CartStorage st, List<Product> products) async {
    if (!isEmpty || isLocked || _resumedSaleId != null) return;
    final String? raw;
    try {
      raw = await st.read();
    } catch (_) {
      return;
    }
    if (raw == null) return;
    final Object? j;
    try {
      j = jsonDecode(raw);
    } catch (_) {
      await st.clear();
      return;
    }
    if (j is! Map || j['v'] != 1) return;
    final Map saved = j;
    final byId = {for (final p in products) p.id: p};
    final missing = <String>[];
    for (final l in (j['lines'] as List? ?? const [])) {
      if (l is! Map) continue;
      final p = byId['${l['productId']}'];
      final q = (l['quantity'] as num?)?.toInt() ?? 0;
      if (p == null || q < 1) {
        missing.add('${l['productId']}');
        continue;
      }
      final pk = l['package'];
      _lines.add(CartLine(p, q, package: pk is Map ? ProductPackage.fromJson(Map<String, dynamic>.from(pk)) : null));
    }
    _discountType = DiscountType.values.firstWhere((d) => d.name == saved['discountType'], orElse: () => DiscountType.amount);
    _discountValue = (j['discountValue'] as num?)?.toDouble() ?? 0;
    _paymentMethod = PaymentMethod.values.firstWhere((m) => m.name == saved['paymentMethod'], orElse: () => PaymentMethod.cash);
    _resumedSaleId = (j['resumedSaleId'] as num?)?.toInt();
    _resumedInvoiceNumber = j['resumedInvoiceNumber'] as String?;
    if (_resumedSaleId != null) {
      _savedLines = {for (final l in _lines) l.key: l.quantity};
      _savedDiscountType = _discountType;
      _savedDiscountValue = _discountValue;
    }
    _pending = PendingCheckout.fromJson(j['pending']);
    final savedCartId = j['cartId'];
    if (savedCartId is String && RegExp(r'^[A-Za-z0-9_-]{16,64}$').hasMatch(savedCartId)) {
      _cartId = savedCartId; // the same unfinished invoice keeps its id
      final items = j['phoneItems'];
      if (items is Map) {
        for (final e in items.entries) {
          final o = PhoneItemOutcome.fromWire(e.value);
          if (o != null && _phoneItems.length < _maxPhoneItems) _phoneItems['${e.key}'] = o;
        }
      }
    }
    if (_lines.isEmpty && _pending == null && _resumedSaleId == null) return;
    _restored = RestoredCart(lines: _lines.length, missing: missing, uncertain: _pending != null);
    notifyListeners();
  }

  /// The invoice as sent to the backend.
  SaleDraft toDraft({bool withPayment = false}) => SaleDraft(
    saleId: _resumedSaleId,
    lines: {for (final l in _lines) l.key: l.quantity},
    discountType: _discountType,
    discountValue: _discountValue,
    paymentMethod: withPayment ? _paymentMethod : null,
  );
}

/// Makes the cashier's [PosCart] available to the POS screen. It lives as
/// long as the login, so switching pages does not lose the current invoice.
class PosCartScope extends InheritedNotifier<PosCart> {
  const PosCartScope({super.key, required PosCart cart, required super.child})
    : super(notifier: cart);

  static PosCart of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<PosCartScope>();
    assert(scope != null, 'PosCartScope not found');
    return scope!.notifier!;
  }

  /// The cart, or null for a user without a POS (System Admin).
  static PosCart? maybeRead(BuildContext context) =>
      context.getInheritedWidgetOfExactType<PosCartScope>()?.notifier;

  static PosCart read(BuildContext context) {
    final scope = context.getInheritedWidgetOfExactType<PosCartScope>();
    assert(scope != null, 'PosCartScope not found');
    return scope!.notifier!;
  }
}
