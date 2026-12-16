import 'package:flutter/material.dart';

import '../l10n/pos_link_strings.dart';
import '../models/app_user.dart';
import '../services/api_http.dart';
import '../services/barcode_lookup_client.dart';
import '../services/health_api_client.dart';
import '../state/connection_monitor.dart';
import '../theme/app_theme.dart';
import 'camera/scanner_camera.dart';
import 'identify/photo_identification.dart';
import 'mobile_app.dart';
import 'mobile_config.dart';
import 'mobile_scan.dart';
import 'phone_link.dart';

/// Home of the Android companion: who is signed in, the desktop connection, and the five actions.
/// Features of a later phase are shown as not available (never as working screens).
class MobileHomePage extends StatefulWidget {
  const MobileHomePage({
    super.key,
    required this.user,
    required this.http,
    required this.link,
    required this.serverUrl,
    required this.cameraFactory,
    required this.locale,
    required this.onLanguage,
    required this.onLogout,
    required this.onChangeServer,
  });

  final AppUser user;
  final ApiHttp http;
  final PhoneLink link;
  final String serverUrl;
  final CameraFactory cameraFactory;
  final Locale locale;
  final ValueChanged<Locale> onLanguage;
  final Future<void> Function() onLogout;
  final Future<void> Function() onChangeServer;

  @override
  State<MobileHomePage> createState() => _MobileHomePageState();
}

class _MobileHomePageState extends State<MobileHomePage> {
  late final ConnectionMonitor _server = ConnectionMonitor(
    HealthApiClient(widget.http),
  )..start();

  @override
  void dispose() {
    _server.dispose();
    super.dispose();
  }

  void _openScanner() => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => ProductScanPage(
        camera: widget.cameraFactory(ScanMode.productBarcode),
        lookup: BarcodeLookupClient(widget.http),
        link: widget.link,
        onPair: _openPairing,
      ),
    ),
  );

  Future<void> _openPairing() => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => PairingScanPage(
        camera: widget.cameraFactory(ScanMode.pairingQr),
        link: widget.link,
      ),
    ),
  );

  void _notAvailable(String title) {
    final t = PosLinkStrings.of(context);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('notAvailableDialog'),
        icon: const Icon(Icons.schedule_rounded, color: AppColors.textMuted),
        title: Text(title),
        content: Text(t.notAvailableBody),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(t.close),
          ),
        ],
      ),
    );
  }

  void _openSettings() => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => MobileSettingsPage(
        user: widget.user,
        serverUrl: widget.serverUrl,
        link: widget.link,
        locale: widget.locale,
        onLanguage: widget.onLanguage,
        onLogout: widget.onLogout,
        onChangeServer: widget.onChangeServer,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final t = PosLinkStrings.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('ClixSell'),
        actions: [
          const Padding(
            padding: EdgeInsetsDirectional.only(end: 4),
            child: Center(child: DemoBadge()),
          ),
          IconButton(
            key: const Key('homeLogout'),
            tooltip: t.logout,
            onPressed: widget.onLogout,
            icon: const Icon(Icons.logout_rounded),
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(AppSpacing.md),
          children: [
            // Long names wrap to a second line instead of being cut off on small phones (seen on a
            // Galaxy A13); the DEMO badge sits in the app bar so the greeting has the full width.
            Text(
              t.hello(widget.user.fullName),
              key: const Key('homeHello'),
              style: const TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                height: 1.25,
              ),
              maxLines: 2,
              softWrap: true,
              overflow: TextOverflow.ellipsis,
            ),
            if (widget.user.storeName != null)
              Text(
                t.storeLabel(widget.user.storeName!),
                key: const Key('homeStore'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: AppColors.textSecondary),
              ),
            const SizedBox(height: AppSpacing.md),
            ListenableBuilder(
              listenable: _server,
              builder: (context, _) =>
                  _server.status == BackendStatus.disconnected
                  ? _Banner(
                      key: const Key('serverOfflineBanner'),
                      text: t.serverOffline,
                      color: AppColors.danger,
                    )
                  : const SizedBox.shrink(),
            ),
            ListenableBuilder(
              listenable: widget.link,
              builder: (context, _) => LinkStatusCard(link: widget.link),
            ),
            const SizedBox(height: AppSpacing.md),
            _Action(
              key: const Key('actionScan'),
              icon: Icons.qr_code_scanner_rounded,
              label: t.scanBarcode,
              onTap: _openScanner,
            ),
            _Action(
              key: const Key('actionPhoto'),
              icon: Icons.photo_camera_outlined,
              label: t.identifyByPhoto,
              unavailable: !PhotoIdentification.available,
              onTap: () => _notAvailable(t.identifyByPhoto),
            ),
            _Action(
              key: const Key('actionPair'),
              icon: Icons.phonelink_rounded,
              label: t.connectToDesktop,
              onTap: _openPairing,
            ),
            _Action(
              key: const Key('actionRequests'),
              icon: Icons.playlist_add_rounded,
              label: t.myProductRequests,
              unavailable: true,
              onTap: () => _notAvailable(t.myProductRequests),
            ),
            _Action(
              key: const Key('actionSettings'),
              icon: Icons.settings_outlined,
              label: t.settings,
              onTap: _openSettings,
            ),
          ],
        ),
      ),
    );
  }
}

/// The desktop connection: not paired / connected (online, busy) / ended.
class LinkStatusCard extends StatelessWidget {
  const LinkStatusCard({super.key, required this.link});

  final PhoneLink link;

  @override
  Widget build(BuildContext context) {
    final t = PosLinkStrings.of(context);
    final s = link.state;
    final (
      IconData icon,
      Color color,
      String title,
      String? detail,
    ) = switch (link.status) {
      PhoneLinkStatus.connected => (
        Icons.phonelink_rounded,
        link.unreachable || s?.desktopOnline != true
            ? AppColors.warning
            : AppColors.success,
        t.pairedWith(s?.desktopName ?? ''),
        link.unreachable
            ? t.serverOffline
            : s?.desktopOnline != true
            ? t.desktopOffline
            : s?.accepting == true
            ? t.desktopReady
            : t.desktopBusy,
      ),
      PhoneLinkStatus.closed => (
        Icons.link_off_rounded,
        AppColors.danger,
        t.connectionEnded(link.closeReason),
        null,
      ),
      PhoneLinkStatus.pairing => (
        Icons.sync_rounded,
        AppColors.primary,
        t.pairing,
        null,
      ),
      PhoneLinkStatus.none => (
        Icons.link_off_rounded,
        AppColors.textMuted,
        t.notPaired,
        null,
      ),
    };
    return Card(
      key: const Key('linkStatusCard'),
      child: ListTile(
        leading: Icon(icon, color: color),
        title: Text(title, key: const Key('linkStatusTitle')),
        subtitle: detail == null
            ? null
            : Text(detail, key: const Key('linkStatusDetail')),
      ),
    );
  }
}

class _Banner extends StatelessWidget {
  const _Banner({super.key, required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.only(bottom: AppSpacing.sm),
    padding: const EdgeInsets.all(AppSpacing.sm),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.1),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Row(
      children: [
        Icon(Icons.wifi_off_rounded, color: color, size: 18),
        const SizedBox(width: AppSpacing.sm),
        Expanded(
          child: Text(text, style: TextStyle(color: color)),
        ),
      ],
    ),
  );
}

class _Action extends StatelessWidget {
  const _Action({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.unavailable = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool unavailable;

  @override
  Widget build(BuildContext context) {
    final t = PosLinkStrings.of(context);
    return Card(
      child: ListTile(
        leading: Icon(
          icon,
          color: unavailable ? AppColors.textMuted : AppColors.primary,
        ),
        title: Text(
          label,
          style: TextStyle(color: unavailable ? AppColors.textMuted : null),
        ),
        subtitle: unavailable ? Text(t.notAvailableYet) : null,
        trailing: unavailable
            ? const Icon(Icons.lock_clock_outlined, color: AppColors.textMuted)
            : const Icon(Icons.chevron_right),
        onTap: onTap,
      ),
    );
  }
}

/// Settings of the phone app only: language, server, account, build, sign out.
class MobileSettingsPage extends StatelessWidget {
  const MobileSettingsPage({
    super.key,
    required this.user,
    required this.serverUrl,
    required this.link,
    required this.locale,
    required this.onLanguage,
    required this.onLogout,
    required this.onChangeServer,
  });

  final AppUser user;
  final String serverUrl;
  final PhoneLink link;
  final Locale locale;
  final ValueChanged<Locale> onLanguage;
  final Future<void> Function() onLogout;
  final Future<void> Function() onChangeServer;

  @override
  Widget build(BuildContext context) {
    final t = PosLinkStrings.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(t.settings)),
      body: SafeArea(
        child: ListView(
          children: [
            ListTile(
              key: const Key('settingsLanguage'),
              leading: const Icon(Icons.language_rounded),
              title: Text(t.language),
              subtitle: Text(
                locale.languageCode == 'ar' ? 'العربية' : 'English',
              ),
              onTap: () => onLanguage(
                locale.languageCode == 'ar'
                    ? const Locale('en')
                    : const Locale('ar'),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.dns_outlined),
              title: Text(t.server),
              subtitle: Directionality(
                textDirection: TextDirection.ltr,
                child: Text(serverUrl),
              ),
              trailing: TextButton(
                key: const Key('settingsChangeServer'),
                onPressed: () async {
                  Navigator.of(context).pop();
                  await onChangeServer();
                },
                child: Text(t.changeServer),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.person_outline_rounded),
              title: Text(t.account),
              subtitle: Text(
                '${user.fullName} · ${user.username}${user.storeName == null ? '' : ' · ${user.storeName}'}',
              ),
            ),
            ListenableBuilder(
              listenable: link,
              builder: (context, _) => link.isConnected
                  ? ListTile(
                      key: const Key('settingsDisconnect'),
                      leading: const Icon(Icons.link_off_rounded),
                      title: Text(t.disconnectFromDesktop),
                      onTap: link.disconnect,
                    )
                  : const SizedBox.shrink(),
            ),
            ListTile(
              leading: const Icon(Icons.info_outline_rounded),
              title: Text(t.buildInfo),
              subtitle: Text(
                '$kBuildLabel${isDemoBuild ? ' · ${t.demoBuildBadge}' : ''}',
              ),
            ),
            const Divider(),
            ListTile(
              key: const Key('settingsLogout'),
              leading: const Icon(
                Icons.logout_rounded,
                color: AppColors.danger,
              ),
              title: Text(
                t.logout,
                style: const TextStyle(color: AppColors.danger),
              ),
              onTap: () async {
                Navigator.of(context).pop();
                await onLogout();
              },
            ),
          ],
        ),
      ),
    );
  }
}
