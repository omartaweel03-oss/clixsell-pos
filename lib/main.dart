import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'config/api_config.dart';
import 'desktop/desktop_startup.dart';
import 'mobile/mobile_app.dart';
import 'models/app_user.dart';
import 'screens/app_shell.dart';
import 'screens/auth/login_page.dart';
import 'screens/startup/server_gate.dart';
import 'services/api_http.dart';
import 'services/product_api_client.dart';
import 'state/auth_session.dart';
import 'state/language_preference.dart';
import 'services/sales_api_client.dart';
import 'state/cart_storage.dart';
import 'state/pos_cart.dart';
import 'state/desktop_pos_link.dart';
import 'services/pos_link_client.dart';
import 'services/package_api_client.dart';
import 'screens/pos/connect_mobile_dialog.dart';
import 'state/product_store.dart';
import 'theme/app_theme.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  // The language chosen last time on this device (Settings → Language).
  final language = await LanguagePreference.load();
  // Android: the mobile COMPANION of the desktop POS (scan and send to the desktop invoice), never
  // the desktop dashboard. Windows and web are unchanged.
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    runApp(MobileApp(initialLocale: language));
    return;
  }
  // Native desktop app (Windows, P-A1): the server address comes from clixsell-client.json and the
  // start screen gets a working store server first. Web: null, unchanged (built-in API_BASE_URL).
  final desktop = await loadDesktopStartup(args, defaultServerUrl: ApiConfig.baseUrl);
  if (desktop == null) {
    runApp(ClixSellApp(http: ApiHttp(), initialLocale: language));
    return;
  }
  runApp(
    ServerGate(
      startup: desktop,
      locale: language,
      builder: (config) => ClixSellApp(
        http: ApiHttp(baseUrl: config.serverUrl),
        initialLocale: language,
      ),
    ),
  );
}

/// Root widget of ClixSell POS.
///
/// Shows the Login screen until someone logs in, then the screens of their
/// role. Also owns the current language: switching to Arabic changes the
/// locale to `ar`, which makes Flutter lay out the whole app right-to-left.
class ClixSellApp extends StatefulWidget {
  const ClixSellApp({super.key, required this.http, this.initialLocale});

  /// Connection to the backend (tests pass one that talks to a fake server).
  final ApiHttp http;
  final Locale? initialLocale;

  @override
  State<ClixSellApp> createState() => _ClixSellAppState();
}

class _ClixSellAppState extends State<ClixSellApp> {
  late Locale _locale = widget.initialLocale ?? const Locale('en');
  late final AuthSession _session = AuthSession(http: widget.http)
    ..addListener(_closeDialogsWhenLoggedOut);
  final _navigator = GlobalKey<NavigatorState>();

  /// When the session ends (logout, expired, account or store deactivated)
  /// no dialog of the previous user may stay open over the login screen.
  void _closeDialogsWhenLoggedOut() {
    if (_session.user == null) {
      _navigator.currentState?.popUntil((route) => route.isFirst);
    }
  }

  /// Changes the language and remembers it on this device.
  void _setLanguage(Locale locale) {
    if (locale.languageCode == _locale.languageCode) return;
    setState(() => _locale = locale);
    LanguagePreference.save(locale);
  }

  void _toggleLanguage() => _setLanguage(
    _locale.languageCode == 'ar' ? const Locale('en') : const Locale('ar'),
  );

  @override
  void dispose() {
    _session
      ..removeListener(_closeDialogsWhenLoggedOut)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AuthSessionScope(
      session: _session,
      child: MaterialApp(
        navigatorKey: _navigator,
        title: 'ClixSell POS',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light(),
        locale: _locale,
        supportedLocales: const [Locale('en'), Locale('ar')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: _Home(
          onToggleLanguage: _toggleLanguage,
          onSetLanguage: _setLanguage,
        ),
      ),
    );
  }
}

/// Login screen when logged out; the user's screens when logged in.
class _Home extends StatelessWidget {
  const _Home({required this.onToggleLanguage, required this.onSetLanguage});

  final VoidCallback onToggleLanguage;
  final ValueChanged<Locale> onSetLanguage;

  @override
  Widget build(BuildContext context) {
    final session = AuthSessionScope.of(context);
    final user = session.user;
    if (user == null) {
      return LoginPage(onToggleLanguage: onToggleLanguage);
    }
    // A new key per login: nothing from a previous user's session survives.
    return _LoggedIn(
      key: ValueKey(session.http.token),
      user: user,
      session: session,
      onToggleLanguage: onToggleLanguage,
      onSetLanguage: onSetLanguage,
    );
  }
}

class _LoggedIn extends StatefulWidget {
  const _LoggedIn({
    super.key,
    required this.user,
    required this.session,
    required this.onToggleLanguage,
    required this.onSetLanguage,
  });

  final AppUser user;
  final AuthSession session;
  final VoidCallback onToggleLanguage;
  final ValueChanged<Locale> onSetLanguage;

  @override
  State<_LoggedIn> createState() => _LoggedInState();
}

class _LoggedInState extends State<_LoggedIn> {
  /// Product data of the user's store (Store Admins and Cashiers only).
  ProductStore? _products;

  /// The cashier's current POS invoice; kept while switching pages.
  PosCart? _cart;

  /// Mobile ↔ Desktop POS link (Android companion): lives as long as the login, ends at logout.
  DesktopPosLink? _link;

  @override
  void initState() {
    super.initState();
    if (widget.user.role.worksInStore) {
      // Products come from the backend API, which returns only this
      // user's store and stores them in the database.
      _products = ProductStore(api: ProductApiClient(widget.session.http));
      // Offline & Sync M1: the unfinished invoice survives a browser refresh (per store and user)
      _cart = PosCart(
        storage: SharedPreferencesCartStorage(
          storeId: widget.user.storeId,
          userId: widget.user.userId,
        ),
      );
      final http = widget.session.http;
      final productApi = ProductApiClient(http);
      final packageApi = PackageApiClient(http);
      _link = DesktopPosLink(
        api: PosLinkClient(http),
        cart: _cart!,
        loadProduct: (id) async {
          try {
            return await productApi.fetchProduct(id);
          } on ApiException catch (e) {
            if (e.isNotFound) return null;
            rethrow;
          }
        },
        loadPackage: (id) async {
          for (final p in await packageApi.list()) {
            if (p.packageId == id) return p;
          }
          return null;
        },
      );
      _loadProductsAndRestoreCart();
      _loadStoreSettings();
    }
  }

  /// Products first, then the invoice saved before a reload (it needs the current products).
  Future<void> _loadProductsAndRestoreCart() async {
    final products = _products!;
    await products.load();
    if (!mounted) return;
    if (products.products.isNotEmpty) {
      await _cart?.restoreSaved(products.products);
      return;
    }
    // products could not be loaded yet (e.g. the server is back later): restore when they arrive
    void once() {
      if (products.products.isEmpty || !mounted) return;
      products.removeListener(once);
      _cart?.restoreSaved(products.products);
    }
    products.addListener(once);
  }

  /// Tax rate and maximum discount of the user's store, for the POS totals.
  Future<void> _loadStoreSettings() async {
    try {
      final store = await SalesApiClient(widget.session.http).storeSettings();
      _cart?.applyStoreSettings(
        taxRate: store.taxRate,
        maxDiscountPercent: store.maxDiscountPercent,
      );
    } on ApiException {
      // The defaults stay; the backend calculates the real totals anyway.
    }
  }

  @override
  void dispose() {
    _link?.dispose();
    _cart?.dispose();
    _products?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shell = AppShell(
      user: widget.user,
      http: widget.session.http,
      onToggleLanguage: widget.onToggleLanguage,
      onSetLanguage: widget.onSetLanguage,
      onLogout: widget.session.logout,
    );
    final products = _products;
    return products == null
        ? shell
        : ProductStoreScope(
            store: products,
            child: PosCartScope(
              cart: _cart!,
              child: DesktopPosLinkScope(link: _link!, child: shell),
            ),
          );
  }
}
