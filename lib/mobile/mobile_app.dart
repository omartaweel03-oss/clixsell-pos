import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:http/http.dart' as http;

import '../config/api_config.dart';
import '../l10n/pos_link_strings.dart';
import '../models/app_user.dart';
import '../services/api_http.dart';
import '../services/pos_link_client.dart';
import '../state/auth_session.dart';
import '../state/language_preference.dart';
import '../theme/app_theme.dart';
import 'camera/scanner_camera.dart';
import 'identify/product_photo.dart';
import 'mobile_config.dart';
import 'mobile_home.dart';
import 'requests/request_draft_store.dart';
import 'phone_link.dart';
import 'server_settings.dart';

/// Makes a camera for a scan screen (tests pass a fake).
typedef CameraFactory = ScannerCamera Function(ScanMode mode);

/// ClixSell on an Android phone: a COMPANION of the desktop POS, not a second POS. It signs in to the
/// store's server, scans product barcodes, and sends confirmed products to the invoice open on the
/// desktop POS of the same account. No checkout, reports, suppliers or settings of the store.
class MobileApp extends StatefulWidget {
  const MobileApp({
    super.key,
    this.client,
    this.cameraFactory,
    this.photoCameraFactory,
    this.store,
    this.initialLocale,
    this.linkFactory,
  });

  /// HTTP client (tests pass a fake server).
  final http.Client? client;
  final CameraFactory? cameraFactory;

  /// The product-photo camera (tests pass a fake).
  final PhotoCameraFactory? photoCameraFactory;
  final MobileServerStore? store;
  final Locale? initialLocale;

  /// Builds the phone link (tests shorten its timings).
  final PhoneLink Function(PosLinkClient api)? linkFactory;

  @override
  State<MobileApp> createState() => _MobileAppState();
}

class _MobileAppState extends State<MobileApp> with WidgetsBindingObserver {
  late Locale _locale = widget.initialLocale ?? const Locale('en');
  late final MobileServerStore _store = widget.store ?? MobileServerStore();
  late final http.Client _client = widget.client ?? http.Client();
  final _navigator = GlobalKey<NavigatorState>();

  bool _loading = true;
  String? _serverUrl;
  ApiHttp? _http;
  AuthSession? _session;
  PhoneLink? _link;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  Future<void> _load() async {
    final url = await _store.load();
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (url != null) _useServer(url);
    });
  }

  void _useServer(String url) {
    _disposeSession();
    _serverUrl = url;
    final h = ApiHttp(client: _client, baseUrl: url);
    _http = h;
    _session = AuthSession(http: h)..addListener(_sessionChanged);
    final api = PosLinkClient(h);
    _link = widget.linkFactory?.call(api) ?? PhoneLink(api);
  }

  void _disposeSession() {
    _session?.removeListener(_sessionChanged);
    _session?.dispose();
    _link?.dispose();
    _session = null;
    _link = null;
    _http = null;
  }

  /// Logged out (by the user, or the server ended the session): back to the sign-in screen, the link
  /// is ended and no screen of the previous user stays open.
  void _sessionChanged() {
    if (_session?.user == null) {
      _link?.disconnect();
      _navigator.currentState?.popUntil((r) => r.isFirst);
    }
    if (mounted) setState(() {});
  }

  /// Sign out: the desktop link is ended first (while the login is still valid; the server also
  /// ends it at logout), then the session.
  Future<void> _logout() async {
    await _link?.disconnect();
    // an explicit sign-out removes any unsent product request from the phone (an EXPIRED session keeps it)
    await RequestDraftStore.clearAll().catchError((_) {});
    await _session?.logout();
  }

  Future<void> _saveServer(String url) async {
    await _store.save(url);
    if (!mounted) return;
    setState(() => _useServer(url));
  }

  /// Settings → Change server: signs out and asks for the address again.
  Future<void> _changeServer() async {
    await _logout();
    await _store.clear();
    if (!mounted) return;
    setState(() {
      _disposeSession();
      _serverUrl = null;
    });
  }

  void _setLanguage(Locale l) {
    setState(() => _locale = l);
    LanguagePreference.save(l);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) _link?.pause();
    if (state == AppLifecycleState.resumed) _link?.resume();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _disposeSession();
    if (widget.client == null) _client.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: _navigator,
      title: 'ClixSell',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      locale: _locale,
      supportedLocales: const [Locale('en'), Locale('ar')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: Builder(builder: (context) => _home(context)),
    );
  }

  Widget _home(BuildContext context) {
    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final session = _session;
    if (_serverUrl == null || session == null) {
      return ServerSetupPage(
        client: _client,
        locale: _locale,
        onLanguage: _setLanguage,
        onSaved: _saveServer,
      );
    }
    final user = session.user;
    // The System Admin has no store: never shown the companion (also refused by the server).
    if (user == null || user.role == UserRole.systemAdmin) {
      return MobileLoginPage(
        key: ValueKey(_serverUrl),
        session: session,
        serverUrl: _serverUrl!,
        locale: _locale,
        onLanguage: _setLanguage,
        onChangeServer: _changeServer,
      );
    }
    return MobileHomePage(
      key: ValueKey(session.http.token),
      user: user,
      http: _http!,
      link: _link!,
      serverUrl: _serverUrl!,
      cameraFactory: widget.cameraFactory ?? DeviceScannerCamera.new,
      photoCameraFactory: widget.photoCameraFactory ?? DevicePhotoCamera.new,
      locale: _locale,
      onLanguage: _setLanguage,
      onLogout: _logout,
      onChangeServer: _changeServer,
    );
  }
}

/// A small DEMO / TEST badge (never shown in a production build).
class DemoBadge extends StatelessWidget {
  const DemoBadge({super.key});

  @override
  Widget build(BuildContext context) {
    if (!isDemoBuild) return const SizedBox.shrink();
    return Container(
      key: const Key('demoBadge'),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: AppColors.warningSoft,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        PosLinkStrings.of(context).demoBuildBadge,
        style: const TextStyle(
          color: AppColors.warning,
          fontWeight: FontWeight.w700,
          fontSize: 11,
        ),
      ),
    );
  }
}

class _LanguageButton extends StatelessWidget {
  const _LanguageButton({required this.locale, required this.onLanguage});

  final Locale locale;
  final ValueChanged<Locale> onLanguage;

  @override
  Widget build(BuildContext context) => TextButton(
    key: const Key('mobileLanguage'),
    onPressed: () => onLanguage(
      locale.languageCode == 'ar' ? const Locale('en') : const Locale('ar'),
    ),
    child: Text(locale.languageCode == 'ar' ? 'English' : 'العربية'),
  );
}

/// First start: the address of the store's server, checked before it is saved.
class ServerSetupPage extends StatefulWidget {
  const ServerSetupPage({
    super.key,
    required this.client,
    required this.locale,
    required this.onLanguage,
    required this.onSaved,
  });

  final http.Client client;
  final Locale locale;
  final ValueChanged<Locale> onLanguage;
  final Future<void> Function(String url) onSaved;

  @override
  State<ServerSetupPage> createState() => _ServerSetupPageState();
}

class _ServerSetupPageState extends State<ServerSetupPage> {
  late final _field = TextEditingController(text: _suggestion());
  bool _busy = false;
  String? _message;
  bool _messageIsError = false;

  /// The emulator's address of its computer in the demo build; nothing to guess otherwise.
  static String _suggestion() =>
      isDemoBuild && ApiConfig.baseUrl.contains('10.0.2.2')
      ? ApiConfig.baseUrl
      : '';

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  Future<void> _test({required bool save}) async {
    final t = PosLinkStrings.of(context);
    final (address, error) = ServerAddress.parse(_field.text);
    if (address == null) {
      setState(() {
        _messageIsError = true;
        _message = switch (error!) {
          ServerAddressError.invalid => t.addressInvalid,
          ServerAddressError.httpsRequired => t.httpsRequired,
          ServerAddressError.httpPrivateOnly => t.httpLocalOnly,
        };
      });
      return;
    }
    setState(() {
      _busy = true;
      _message = t.testing;
      _messageIsError = false;
    });
    final probe = await probeServer(widget.client, address.url);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _messageIsError = probe != ServerProbe.ready;
      _message = switch (probe) {
        ServerProbe.ready => t.serverOk,
        ServerProbe.starting => t.serverStarting,
        ServerProbe.unreachable => t.serverUnreachableMobile,
        ServerProbe.notClixSell => t.serverNotClixSell,
      };
    });
    if (save && probe == ServerProbe.ready) await widget.onSaved(address.url);
  }

  @override
  Widget build(BuildContext context) {
    final t = PosLinkStrings.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('ClixSell'),
        actions: [
          _LanguageButton(locale: widget.locale, onLanguage: widget.onLanguage),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(AppSpacing.lg),
          children: [
            const Align(
              alignment: AlignmentDirectional.centerStart,
              child: DemoBadge(),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              t.serverTitle,
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              t.serverBody,
              style: const TextStyle(color: AppColors.textSecondary),
            ),
            const SizedBox(height: AppSpacing.lg),
            Directionality(
              textDirection: TextDirection.ltr,
              child: TextField(
                key: const Key('serverField'),
                controller: _field,
                keyboardType: TextInputType.url,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: t.serverAddress,
                  hintText: t.serverHint,
                ),
                onSubmitted: (_) => _test(save: true),
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            if (_message != null)
              Text(
                _message!,
                key: const Key('serverMessage'),
                style: TextStyle(
                  color: _messageIsError ? AppColors.danger : AppColors.success,
                ),
              ),
            const SizedBox(height: AppSpacing.md),
            OutlinedButton(
              key: const Key('serverTest'),
              onPressed: _busy ? null : () => _test(save: false),
              child: Text(t.testConnection),
            ),
            const SizedBox(height: AppSpacing.sm),
            FilledButton(
              key: const Key('serverSave'),
              onPressed: _busy ? null : () => _test(save: true),
              child: Text(t.saveAndContinue),
            ),
          ],
        ),
      ),
    );
  }
}

/// Sign-in on the phone (Store Admin or Cashier; the System Admin is refused). The password is
/// never stored; the login token stays in memory only.
class MobileLoginPage extends StatefulWidget {
  const MobileLoginPage({
    super.key,
    required this.session,
    required this.serverUrl,
    required this.locale,
    required this.onLanguage,
    required this.onChangeServer,
  });

  final AuthSession session;
  final String serverUrl;
  final Locale locale;
  final ValueChanged<Locale> onLanguage;
  final VoidCallback onChangeServer;

  @override
  State<MobileLoginPage> createState() => _MobileLoginPageState();
}

class _MobileLoginPageState extends State<MobileLoginPage> {
  final _user = TextEditingController();
  final _pass = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _user.dispose();
    _pass.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    final t = PosLinkStrings.of(context);
    if (_user.text.trim().isEmpty || _pass.text.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.session.login(_user.text, _pass.text);
      if (widget.session.user?.role == UserRole.systemAdmin) {
        await widget.session.logout();
        if (mounted) setState(() => _error = t.systemAdminNotAllowed);
      }
    } on ApiException catch (e) {
      if (mounted) {
        setState(() {
          _error = e.isNetworkError
              ? t.serverUnreachableMobile
              : e.code == 'ACCOUNT_LOCKED'
              ? t.accountLocked
              : t.wrongLogin;
        });
      }
    } finally {
      _pass.clear(); // never kept
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = PosLinkStrings.of(context);
    final expired = widget.session.sessionExpired;
    return Scaffold(
      appBar: AppBar(
        title: const Text('ClixSell'),
        actions: [
          _LanguageButton(locale: widget.locale, onLanguage: widget.onLanguage),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(AppSpacing.lg),
          children: [
            const Align(
              alignment: AlignmentDirectional.centerStart,
              child: DemoBadge(),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              t.signIn,
              style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w800),
            ),
            Text(
              t.companionSubtitle,
              style: const TextStyle(color: AppColors.textSecondary),
            ),
            const SizedBox(height: AppSpacing.xs),
            Directionality(
              textDirection: TextDirection.ltr,
              child: Text(
                widget.serverUrl,
                key: const Key('loginServer'),
                style: const TextStyle(
                  color: AppColors.textMuted,
                  fontSize: 12,
                ),
              ),
            ),
            if (expired && _error == null) ...[
              const SizedBox(height: AppSpacing.md),
              Text(
                t.sessionExpired,
                style: const TextStyle(color: AppColors.warning),
              ),
            ],
            const SizedBox(height: AppSpacing.lg),
            TextField(
              key: const Key('mobileUsername'),
              controller: _user,
              autocorrect: false,
              textInputAction: TextInputAction.next,
              decoration: InputDecoration(labelText: t.username),
            ),
            const SizedBox(height: AppSpacing.md),
            TextField(
              key: const Key('mobilePassword'),
              controller: _pass,
              obscureText: true,
              enableSuggestions: false,
              autocorrect: false,
              decoration: InputDecoration(labelText: t.password),
              onSubmitted: (_) => _signIn(),
            ),
            if (_error != null) ...[
              const SizedBox(height: AppSpacing.md),
              Text(
                _error!,
                key: const Key('mobileLoginError'),
                style: const TextStyle(color: AppColors.danger),
              ),
            ],
            const SizedBox(height: AppSpacing.lg),
            FilledButton(
              key: const Key('mobileSignIn'),
              onPressed: _busy ? null : _signIn,
              child: Text(_busy ? t.signingIn : t.signIn),
            ),
            const SizedBox(height: AppSpacing.sm),
            TextButton(
              key: const Key('loginChangeServer'),
              onPressed: _busy ? null : widget.onChangeServer,
              child: Text(t.changeServer),
            ),
          ],
        ),
      ),
    );
  }
}
