import 'package:flutter/material.dart';

import '../../l10n/app_strings.dart';
import '../../models/product.dart';
import '../../models/product_category.dart';
import '../../models/sale.dart';
import '../../services/api_http.dart';
import '../../services/sales_api_client.dart';
import '../../services/url_opener.dart' show openReceiptPage;
import '../../services/health_api_client.dart';
import '../../services/purchase_api_client.dart' show newClientId;
import '../../state/connection_monitor.dart';
import '../../state/pos_cart.dart';
import '../../state/product_store.dart';
import '../../theme/app_theme.dart';
import '../../widgets/min_width_scroll.dart';
import '../../services/shift_api_client.dart';
import '../shifts/pos_shift_bar.dart';
import '../../services/favorite_api_client.dart';
import '../../models/product_package.dart';
import '../../services/package_api_client.dart';
import 'package_choice_dialog.dart';
import '../../widgets/page_header.dart';
import 'cash_payment_dialog.dart';
import 'cheque_payment_dialog.dart';
import 'pos_dialogs.dart';
import 'pos_resume.dart';
import 'pos_widgets.dart';
import 'connect_mobile_dialog.dart';
import '../../l10n/pos_link_strings.dart';
import '../../state/desktop_pos_link.dart';

/// Cashier Dashboard / POS screen (report Figure 3.2).
///
/// Products come from the user's own store (GET /api/products). The invoice
/// is built in [PosCart]; suspending, completing, cancelling and returns go
/// to the backend, which checks stock, calculates the totals and saves
/// everything for this store only.
class PosPage extends StatefulWidget {
  const PosPage({
    super.key,
    required this.api,
    this.message,
    this.shifts,
    this.favorites,
    this.packages,
    this.health,
  });

  final SalesApiClient api;

  /// Cash shifts (store upgrade, features 1–2); null = no shift bar (e.g. in tests).
  final ShiftApiClient? shifts;

  /// POS favorites (feature 5); null = no Favorites filter.
  final FavoriteApiClient? favorites;

  /// Cartons / boxes (feature 6); null = pieces only.
  final PackageApiClient? packages;

  /// Offline & Sync M1: the local backend's health check (null = no connection indicator).
  final HealthApiClient? health;

  /// Shown once when the page opens (e.g. "Invoice INV-000003 resumed").
  final String? message;

  @override
  State<PosPage> createState() => _PosPageState();
}

class _PosPageState extends State<PosPage> {
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  ProductCategory? _category;

  /// The "Favorites" filter next to "All": only the Store Admin's favorites, in their order.
  /// Exclusive with [_category] (All = neither).
  bool _favoritesOnly = false;
  bool _busy = false;

  /// The POS has its own messenger so messages appear above the action bar
  /// instead of covering its buttons.
  final _messengerKey = GlobalKey<ScaffoldMessengerState>();
  final _shiftBar = GlobalKey<PosShiftBarState>();
  List<String> _favoriteIds = const [];

  /// Offline & Sync M1: is the local store backend answering?
  ConnectionMonitor? _connection;

  @override
  void initState() {
    super.initState();
    final message = widget.message;
    if (message != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _toast(message);
      });
    }
    _refreshStoreSettings();
    _loadFavorites();
    _loadPackages();
    final health = widget.health;
    if (health != null) _connection = ConnectionMonitor(health)..start();
  }

  /// The Mobile ↔ Desktop link of this login (null in tests and where none is provided).
  DesktopPosLink? _link;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final link = DesktopPosLinkScope.maybeOf(context);
    if (!identical(link, _link)) {
      if (_link?.onItem == _onPhoneItem) _link?.onItem = null;
      _link = link;
      link?.onItem = _onPhoneItem;
    }
  }

  /// A product the paired phone sent: the cashier sees what happened to it.
  void _onPhoneItem(PhoneItemEvent e) {
    if (!mounted) return;
    final t = PosLinkStrings.of(context);
    if (e.outcome == PhoneItemOutcome.added) {
      _toast(t.fromPhoneAdded(e.productName, e.quantity));
    } else {
      _toast(t.fromPhoneRefused(e.productName, t.outcome(e.outcome.wire)), error: true);
    }
  }

  /// A pending checkout locks the invoice: tells the cashier and returns true.
  bool _lockedByCheckout() {
    if (!PosCartScope.read(context).isLocked) return false;
    _toast(AppStrings.of(context).checkoutLocked, error: true);
    return true;
  }

  /// The invoice restored after a reload (once): a short message.
  void _announceRestore(PosCart cart) {
    final r = cart.takeRestored();
    if (r == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final s = AppStrings.of(context);
      _toast(r.missing.isEmpty ? s.cartRestored(r.lines) : '${s.cartRestored(r.lines)} ${s.cartRestoredMissing}');
    });
  }

  /// Active packages of the store (prices come from the backend at checkout anyway).
  Future<void> _loadPackages() async {
    final api = widget.packages;
    if (api == null) return;
    try {
      final all = await api.list();
      if (mounted) PosCartScope.read(context).packages = all;
    } catch (_) {
      // pieces only; the backend still decides every price
    }
  }

  List<ProductPackage> _packagesOf(String productId) => [
    for (final p in PosCartScope.read(context).packages)
      if (p.productId == productId && p.active) p,
  ];

  Future<void> _loadFavorites() async {
    final api = widget.favorites;
    if (api == null) return;
    try {
      final ids = await api.list();
      if (mounted) setState(() => _favoriteIds = ids);
    } catch (_) {
      // no favorites: the Favorites filter shows its empty message; the grid works as before
    }
  }

  /// The store's tax rate and maximum discount may have been changed in
  /// Settings since login: read them again each time the POS opens, so the
  /// totals on screen match what the backend will calculate.
  Future<void> _refreshStoreSettings() async {
    try {
      final store = await widget.api.storeSettings();
      if (!mounted) return;
      PosCartScope.read(context).applyStoreSettings(
        taxRate: store.taxRate,
        maxDiscountPercent: store.maxDiscountPercent,
        cashRoundingMinor: store.cashRoundingMinor,
      );
    } on ApiException {
      // Keep the values read at login; the backend calculates the real totals.
    }
  }

  @override
  void dispose() {
    if (_link?.onItem == _onPhoneItem) _link?.onItem = null;
    _connection?.dispose();
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  // ── Helpers ──────────────────────────────────────────────────────────────

  void _toast(String message, {bool error = false}) {
    _messengerKey.currentState
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: error ? AppColors.danger : null,
          duration: const Duration(seconds: 3),
          // Floating and narrow, centred over the invoice column: never over
          // the checkout footer (Complete Sale) in the summary column.
          behavior: SnackBarBehavior.floating,
          width: (MediaQuery.sizeOf(context).width - 32).clamp(200.0, 440.0),
        ),
      );
  }

  List<Product> _visibleProducts(List<Product> all) {
    final q = _search.text.trim().toLowerCase();
    bool matches(Product p) =>
        q.isEmpty ||
        p.name.toLowerCase().contains(q) ||
        p.barcode.contains(q) ||
        p.category.labelEn.toLowerCase().contains(q) ||
        p.category.labelAr.contains(q);
    if (_favoritesOnly) {
      // the Store Admin's order; favorites that no longer exist are skipped
      return [
        for (final id in _favoriteIds) ...all.where((p) => p.id == id && matches(p)),
      ];
    }
    return all.where((p) => (_category == null || p.category == _category) && matches(p)).toList();
  }

  Future<void> _reloadProducts() async {
    final store = ProductStoreScope.read(context);
    final cart = PosCartScope.read(context);
    await store.load();
    cart.refreshProducts(store.products);
  }

  // ── Adding products ──────────────────────────────────────────────────────

  /// A tap on a product: pieces, or — when it has cartons / boxes — the unit to sell.
  Future<void> _add(Product product) async {
    final packs = _packagesOf(product.id);
    if (packs.isEmpty) return _addUnit(product, null);
    final choice = await showDialog<Object>(
      context: context,
      builder: (ctx) => PackageChoiceDialog(product: product, packages: packs),
    );
    if (!mounted || choice == null) return;
    _addUnit(product, choice is ProductPackage ? choice : null);
  }

  void _addUnit(Product product, ProductPackage? package) {
    final s = AppStrings.of(context);
    switch (PosCartScope.read(context).add(product, package: package)) {
      case AddResult.added:
        break;
      case AddResult.outOfStock:
        _toast(s.outOfStockMsg(product.name), error: true);
      case AddResult.stockLimit:
        _toast(s.stockLimit(product.name, product.quantity), error: true);
      case AddResult.locked:
        _toast(s.checkoutLocked, error: true);
    }
  }

  void _increment(String productId) {
    final s = AppStrings.of(context);
    final cart = PosCartScope.read(context);
    if (_lockedByCheckout()) return;
    if (cart.increment(productId) == AddResult.stockLimit) {
      final p = cart.lineFor(productId)!.product;
      _toast(s.stockLimit(p.name, p.quantity), error: true);
    }
  }

  /// Enter in the search box: a scanned / typed barcode adds the product.
  void _onSearchSubmitted(String text) {
    final s = AppStrings.of(context);
    final code = text.trim();
    if (code.isEmpty) return;
    final products = ProductStoreScope.read(context).products;
    // a carton / box barcode (feature 6) adds that package directly
    for (final pkg in PosCartScope.read(context).packages) {
      if (pkg.active && pkg.barcode == code) {
        final product = products.where((p) => p.id == pkg.productId).firstOrNull;
        if (product != null) {
          _addUnit(product, pkg);
          _search.clear();
          setState(() {});
          _searchFocus.requestFocus();
          return;
        }
      }
    }
    final exact = products.where((p) => p.barcode == code).toList();
    final matches = exact.isNotEmpty ? exact : _visibleProducts(products);
    if (matches.length == 1) {
      _add(matches.first);
      _search.clear();
      setState(() {});
    } else if (matches.isEmpty && RegExp(r'^\d+$').hasMatch(code)) {
      _toast(s.barcodeNotFound(code), error: true);
    }
    _searchFocus.requestFocus();
  }

  // ── Invoice actions ──────────────────────────────────────────────────────

  Future<void> _discount() async {
    await showDialog<void>(
      context: context,
      builder: (_) => DiscountDialog(cart: PosCartScope.read(context)),
    );
  }

  /// Asks before clearing the invoice: no phone item may arrive while the question is open.
  Future<void> _clearAll() async {
    final release = PosCartScope.read(context).holdPhoneItems();
    try {
      await _clearAllHeld();
    } finally {
      release();
    }
  }

  Future<void> _clearAllHeld() async {
    final s = AppStrings.of(context);
    final cart = PosCartScope.read(context);
    if (_lockedByCheckout()) return;
    final ok = await confirmAction(
      context,
      title: s.confirmCancelTitle,
      body: s.confirmCancelBody,
      confirmLabel: s.clearAll,
      cancelLabel: s.keepInvoice,
      icon: Icons.delete_outline_rounded,
      color: AppColors.danger,
    );
    if (ok) cart.clearLines();
  }

  bool _askingCash = false;

  /// While the payment is taken (dialog open, request on its way) nothing from the paired phone may
  /// change the invoice: the amount shown and the body sent must stay the invoice that is paid.
  Future<void> _complete() async {
    final release = PosCartScope.read(context).holdPhoneItems();
    try {
      await _completeHeld();
    } finally {
      release();
    }
  }

  Future<void> _completeHeld() async {
    final s = AppStrings.of(context);
    final cart = PosCartScope.read(context);
    if (_busy || _askingCash) return;
    final Map<String, dynamic> body;
    final pending = cart.pendingCheckout;
    if (pending != null) {
      // Offline & Sync M1: a checkout whose outcome is unknown is sent again EXACTLY as before
      // (same request id): the backend returns the sale it may already have completed.
      body = pending.body;
    } else {
      if (cart.isEmpty) return;
      var draft = cart.toDraft(withPayment: true);
      // Cash: ask how much the customer gave (feature 3). The server checks
      // it against its own total and answers with the change.
      if (cart.paymentMethod == PaymentMethod.cash) {
        _askingCash = true; // a second Complete cannot open a second dialog
        final CashPayment? received;
        try {
          // V10: today's foreign rates (if any); an ILS sale never waits on them succeeding
          final rates = await widget.api.fxRates();
          if (!mounted) return;
          received = await CashPaymentDialog.showWithCurrencies(context, cart.amountDueCents, rates);
        } finally {
          _askingCash = false;
        }
        if (!mounted || received == null) return;
        draft = received.isForeign
            ? draft.withForeignCash(received.currency, received.foreignAmount!, received.appliedRateId!)
            : draft.withCashReceived(received.ilsCents!);
      } else if (cart.paymentMethod == PaymentMethod.cheque) {
        // feature 9: the cheque handed over; the backend checks it and records it RECEIVED
        _askingCash = true;
        final Map<String, dynamic>? details;
        try {
          details = await ChequePaymentDialog.show(context, cart.totalCents);
        } finally {
          _askingCash = false;
        }
        if (!mounted || details == null) return;
        draft = draft.withCheque(details);
      }
      // one id per checkout, kept (with the exact body) until the backend answers
      final id = 'pos-${newClientId()}';
      body = draft.withClientRequestId(id).toJson();
      cart.beginCheckout(id, body);
    }
    setState(() => _busy = true);
    // the id is stored before the request leaves: a reload during the request can still retry it
    await cart.persistNow();
    try {
      final sale = await widget.api.completeSaleBody(body);
      _connection?.reportReachable();
      cart.checkoutCompleted();
      if (!mounted) return;
      setState(() => _busy = false);
      _toast(s.saleCompleted(sale.invoiceNumber));
      await _reloadProducts();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (_) => ReceiptDialog(
          sale: sale,
          receiptUrl: () => widget.api.receiptPageUrl(sale.saleId),
          open: (url) =>
              openReceiptPage(url, apiBaseUrl: widget.api.apiBaseUrl),
        ),
      );
    } on ApiException catch (e) {
      if (e.isNetworkError) {
        // no answer: the sale MAY be recorded — never reported as failed; retry or discard only
        _connection?.reportUnreachable();
        final again = cart.checkoutUncertain;
        cart.checkoutUnanswered();
        if (mounted) _toast(again ? s.stillNoAnswer : s.checkoutUncertainBody, error: true);
        return;
      }
      // the backend answered with a refusal: nothing was recorded, the invoice can change again
      cart.checkoutRefused();
      if (!mounted) return;
      setState(() => _busy = false);
      if (e.code == 'INSUFFICIENT_STOCK') {
        await _reloadProducts();
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            icon: const Icon(
              Icons.inventory_2_outlined,
              color: AppColors.danger,
              size: 36,
            ),
            title: Text(s.notEnoughStockTitle),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final e in e.fieldErrors.entries)
                  Text('• ${e.key}: ${e.value}'),
              ],
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text(s.close),
              ),
            ],
          ),
        );
      } else {
        _toast(describeApiError(e, s), error: true);
        if (e.code == 'SHIFT_REQUIRED') _shiftBar.currentState?.reload();
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Drops an uncertain checkout after a clear warning that it may already be recorded.
  Future<void> _discardUncertain() async {
    final s = AppStrings.of(context);
    final cart = PosCartScope.read(context);
    if (!cart.checkoutUncertain || _busy) return;
    final ok = await confirmAction(
      context,
      title: s.discardUncertainTitle,
      body: s.discardUncertainBody,
      confirmLabel: s.discardUncertain,
      cancelLabel: s.keepInvoice,
      icon: Icons.warning_amber_rounded,
      color: AppColors.danger,
    );
    if (ok) cart.discardUncertainCheckout();
  }

  /// The invoice sent to be suspended is cleared afterwards: no phone item may arrive in between.
  Future<void> _suspend() async {
    final release = PosCartScope.read(context).holdPhoneItems();
    try {
      await _suspendHeld();
    } finally {
      release();
    }
  }

  Future<void> _suspendHeld() async {
    final s = AppStrings.of(context);
    final cart = PosCartScope.read(context);
    if (_lockedByCheckout()) return;
    if (cart.isEmpty) {
      _toast(s.emptyInvoiceBody, error: true);
      return;
    }
    setState(() => _busy = true);
    try {
      final sale = await widget.api.suspend(cart.toDraft());
      cart.reset();
      if (mounted) _toast(s.invoiceSuspended(sale.invoiceNumber));
    } on ApiException catch (e) {
      if (mounted) _toast(describeApiError(e, s), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openSuspended() async {
    final s = AppStrings.of(context);
    final cart = PosCartScope.read(context);
    if (_lockedByCheckout()) return;
    final sale = await showDialog<Sale>(
      context: context,
      builder: (_) => SuspendedInvoicesDialog(
        api: widget.api,
        onCanceled: (id) {
          if (cart.resumedSaleId == id) cart.reset();
        },
      ),
    );
    if (sale == null || !mounted) return;
    final missing = await loadSuspendedIntoCart(context, sale);
    if (missing == null || !mounted) return;
    _toast(resumedMessage(s, sale, missing));
  }

  /// Asks before clearing the invoice: no phone item may arrive while the question is open.
  Future<void> _newInvoice() async {
    final release = PosCartScope.read(context).holdPhoneItems();
    try {
      await _newInvoiceHeld();
    } finally {
      release();
    }
  }

  Future<void> _newInvoiceHeld() async {
    final s = AppStrings.of(context);
    final cart = PosCartScope.read(context);
    if (_lockedByCheckout()) return;
    if (!cart.isEmpty) {
      final ok = await confirmAction(
        context,
        title: s.confirmNewInvoiceTitle,
        body: s.confirmNewInvoiceBody,
        confirmLabel: s.yesContinue,
        cancelLabel: s.keepInvoice,
      );
      if (!ok) return;
    }
    cart.reset();
    _searchFocus.requestFocus();
  }

  /// Asks before clearing the invoice: no phone item may arrive while the question is open.
  Future<void> _cancel() async {
    final release = PosCartScope.read(context).holdPhoneItems();
    try {
      await _cancelHeld();
    } finally {
      release();
    }
  }

  Future<void> _cancelHeld() async {
    final s = AppStrings.of(context);
    final cart = PosCartScope.read(context);
    if (_lockedByCheckout()) return;
    final resumed = cart.resumedSaleId;
    if (cart.isEmpty && resumed == null) return;
    final ok = await confirmAction(
      context,
      title: s.confirmCancelTitle,
      body: resumed == null
          ? s.confirmCancelBody
          : s.confirmCancelSuspendedBody(cart.invoiceNumber!),
      confirmLabel: s.cancelInvoice,
      cancelLabel: s.keepInvoice,
      icon: Icons.highlight_off_rounded,
      color: AppColors.danger,
    );
    if (!ok || !mounted) return;
    if (resumed != null) {
      try {
        final sale = await widget.api.cancelSuspended(resumed);
        if (mounted) _toast(s.invoiceCanceled(sale.invoiceNumber));
      } on ApiException catch (e) {
        if (mounted) _toast(describeApiError(e, s), error: true);
        return;
      }
    } else {
      _toast(s.invoiceCleared);
    }
    cart.reset();
  }

  Future<void> _return() async {
    final result = await showDialog<ReturnResult>(
      context: context,
      builder: (_) => ReturnDialog(api: widget.api),
    );
    if (result != null && mounted) await _reloadProducts();
  }

  // ── Layout ───────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final store = ProductStoreScope.of(context);
    final cart = PosCartScope.of(context);
    _announceRestore(cart);
    final products = _visibleProducts(store.products);
    final categories = [
      for (final c in ProductCategory.values)
        if (store.products.any((p) => p.category == c)) c,
    ];

    final productsPanel = PosProductsPanel(
      products: products,
      categories: categories,
      selectedCategory: _category,
      onCategory: (c) => setState(() {
        _category = c;
        _favoritesOnly = false;
      }),
      favoritesSelected: _favoritesOnly,
      onFavorites: widget.favorites == null
          ? null
          : () => setState(() {
              _favoritesOnly = true;
              _category = null;
            }),
      onAdd: _add,
      cart: cart,
    );
    Widget invoicePanel({bool shrink = false}) => PosInvoicePanel(
      cart: cart,
      shrinkWrap: shrink,
      onIncrement: _increment,
      onDiscount: _discount,
      onClear: _clearAll,
    );
    final summary = PosSummaryPanel(cart: cart);
    final footer = PosCheckoutFooter(
      cart: cart,
      busy: _busy,
      onComplete: _complete,
    );
    final actionBar = PosActionBar(
      onNew: _newInvoice,
      onSuspend: _suspend,
      onReturn: _return,
      onCancel: _cancel,
    );

    return LayoutBuilder(
      builder: (context, c) {
        final pad = c.maxWidth < 600 ? AppSpacing.md : AppSpacing.xl;
        Widget page(Widget body) => ScaffoldMessenger(
          key: _messengerKey,
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: Padding(
              padding: EdgeInsets.fromLTRB(pad, pad, pad, AppSpacing.md),
              child: body,
            ),
            bottomNavigationBar: Padding(
              padding: EdgeInsets.fromLTRB(pad, 0, pad, pad),
              child: actionBar,
            ),
          ),
        );
        final header = _PosHeader(
          search: _search,
          focus: _searchFocus,
          onChanged: () => setState(() {}),
          onSubmitted: _onSearchSubmitted,
          onSuspended: _openSuspended,
          mobile: _link == null ? null : MobileLinkButton(link: _link!),
        );

        // Figure 3.2 at every size: summary | invoice | products. On narrow
        // screens the three columns keep their size and scroll sideways.
        return page(
          MinWidthScroll(
            minWidth: 1100,
            fillHeight: true,
            child: Column(
              children: [
                if (widget.shifts != null)
                  PosShiftBar(
                    key: _shiftBar,
                    api: widget.shifts!,
                    onMessage: (m, {error = false}) => _toast(m, error: error),
                  ),
                if (PosCartScope.of(context).checkoutUncertain)
                  UncertainCheckoutBanner(
                    busy: _busy,
                    onRetry: _complete,
                    onDiscard: _discardUncertain,
                  ),
                if (_connection != null)
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: ConnectionIndicator(
                      monitor: _connection!,
                      uncertain: PosCartScope.of(context).checkoutUncertain,
                    ),
                  ),
                header,
                const SizedBox(height: AppSpacing.lg),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Summary and payment methods scroll if the window
                      // is short; the checkout footer (total + Complete
                      // Sale) is outside the scroll and always visible.
                      SizedBox(
                        width: 300,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(
                              child: SingleChildScrollView(child: summary),
                            ),
                            const SizedBox(height: AppSpacing.sm),
                            footer,
                          ],
                        ),
                      ),
                      const SizedBox(width: AppSpacing.lg),
                      Expanded(flex: 5, child: invoicePanel()),
                      const SizedBox(width: AppSpacing.lg),
                      Expanded(flex: 6, child: productsPanel),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _PosHeader extends StatelessWidget {
  const _PosHeader({
    required this.search,
    required this.focus,
    required this.onChanged,
    required this.onSubmitted,
    required this.onSuspended,
    this.mobile,
  });

  /// "Connect Mobile Device" (Android companion); null = not shown.
  final Widget? mobile;

  final TextEditingController search;
  final FocusNode focus;
  final VoidCallback onChanged;
  final ValueChanged<String> onSubmitted;
  final VoidCallback onSuspended;

  @override
  Widget build(BuildContext context) {
    final s = AppStrings.of(context);
    final title = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          s.posTitle,
          style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800),
        ),
        Text(
          s.posSubtitle,
          style: const TextStyle(color: AppColors.textSecondary),
        ),
      ],
    );
    // A2: the hint disappears while typing; MergeSemantics + Semantics give the
    // field a stable accessible name (same look, same hint).
    final searchField = Tooltip(
      message: s.posSearchTooltip,
      child: MergeSemantics(
        child: Semantics(
          label: s.posSearchHint,
          child: TextField(
            key: const Key('posSearchField'),
            controller: search,
            focusNode: focus,
            autofocus: true,
            onChanged: (_) => onChanged(),
            onSubmitted: onSubmitted,
            decoration: InputDecoration(
              hintText: s.posSearchHint,
              fillColor: AppColors.surface,
              prefixIcon: const Icon(
                Icons.search_rounded,
                color: AppColors.textMuted,
              ),
              suffixIcon: const Icon(
                Icons.qr_code_scanner_rounded,
                color: AppColors.primary,
              ),
            ),
          ),
        ),
      ),
    );
    final suspended = OutlinedButton.icon(
      key: const Key('openSuspendedButton'),
      onPressed: onSuspended,
      icon: const Icon(Icons.pause_circle_outline_rounded, size: 18),
      label: Text(s.suspendedInvoices),
    );
    final date = Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppSpacing.radiusSm + 2),
        border: Border.all(color: AppColors.border),
      ),
      child: Text(
        MaterialLocalizations.of(context).formatFullDate(DateTime.now()),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
      ),
    );

    return LayoutBuilder(
      builder: (context, c) {
        if (c.maxWidth < 900) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              title,
              const SizedBox(height: AppSpacing.md),
              Row(
                children: [
                  Expanded(child: searchField),
                  const SizedBox(width: AppSpacing.sm),
                  suspended,
                  if (mobile != null) ...[const SizedBox(width: AppSpacing.sm), mobile!],
                ],
              ),
            ],
          );
        }
        return Row(
          children: [
            Expanded(flex: 3, child: title),
            Flexible(
              flex: 4,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 380),
                child: searchField,
              ),
            ),
            const SizedBox(width: AppSpacing.md),
            suspended,
            if (mobile != null) ...[const SizedBox(width: AppSpacing.sm), mobile!],
            const SizedBox(width: AppSpacing.md),
            Flexible(flex: 2, child: date),
          ],
        );
      },
    );
  }
}
