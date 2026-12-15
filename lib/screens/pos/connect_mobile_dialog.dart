import 'dart:async';

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../l10n/pos_link_strings.dart';
import '../../state/desktop_pos_link.dart';
import '../../theme/app_theme.dart';

/// Makes the desktop's [DesktopPosLink] available to the POS page (null where there is none).
class DesktopPosLinkScope extends InheritedNotifier<DesktopPosLink> {
  const DesktopPosLinkScope({super.key, required DesktopPosLink link, required super.child})
    : super(notifier: link);

  static DesktopPosLink? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DesktopPosLinkScope>()?.notifier;
}

/// The small status button on the POS screen: "Connect Mobile Device", or the link's state.
class MobileLinkButton extends StatelessWidget {
  const MobileLinkButton({super.key, required this.link});

  final DesktopPosLink link;

  @override
  Widget build(BuildContext context) {
    final t = PosLinkStrings.of(context);
    final (IconData icon, String label, Color color) = switch (link.status) {
      DesktopLinkStatus.connected => (Icons.phone_android_rounded, t.phoneConnected, AppColors.success),
      DesktopLinkStatus.waiting || DesktopLinkStatus.creating => (
        Icons.qr_code_2_rounded,
        t.waitingForPhone,
        AppColors.primary,
      ),
      _ => (Icons.add_to_home_screen_rounded, t.connectMobile, AppColors.primary),
    };
    // Compact (icon only, the state in the tooltip and colour): it sits in the POS header row and
    // must not take space from the invoice on small screens.
    return Tooltip(
      message: label,
      child: Semantics(
        label: label,
        button: true,
        child: IconButton.outlined(
          key: const Key('connectMobileButton'),
          onPressed: () => ConnectMobileDialog.show(context, link),
          icon: Icon(icon, color: color),
        ),
      ),
    );
  }
}

/// "Connect Mobile Device": a short-lived, single-use QR code for the phone of the same account.
class ConnectMobileDialog extends StatefulWidget {
  const ConnectMobileDialog({super.key, required this.link});

  final DesktopPosLink link;

  static Future<void> show(BuildContext context, DesktopPosLink link) {
    if (!link.isActive) unawaited(link.start());
    return showDialog<void>(context: context, builder: (_) => ConnectMobileDialog(link: link));
  }

  @override
  State<ConnectMobileDialog> createState() => _ConnectMobileDialogState();
}

class _ConnectMobileDialogState extends State<ConnectMobileDialog> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = PosLinkStrings.of(context);
    return ListenableBuilder(
      listenable: widget.link,
      builder: (context, _) {
        final link = widget.link;
        return AlertDialog(
          key: const Key('connectMobileDialog'),
          title: Row(
            children: [
              const Icon(Icons.phone_android_rounded, color: AppColors.primary),
              const SizedBox(width: AppSpacing.sm),
              Expanded(child: Text(t.connectMobile)),
            ],
          ),
          content: SizedBox(width: 380, child: SingleChildScrollView(child: _body(context, t, link))),
          actions: [
            if (link.isActive)
              TextButton(
                key: const Key('mobileDisconnect'),
                onPressed: () => link.disconnect(),
                child: Text(t.disconnect),
              ),
            if (link.status == DesktopLinkStatus.closed || link.status == DesktopLinkStatus.off)
              TextButton(
                key: const Key('mobileNewCode'),
                onPressed: () => link.start(),
                child: Text(t.newCode),
              ),
            FilledButton(onPressed: () => Navigator.of(context).pop(), child: Text(t.close)),
          ],
        );
      },
    );
  }

  Widget _body(BuildContext context, PosLinkStrings t, DesktopPosLink link) {
    switch (link.status) {
      case DesktopLinkStatus.creating:
        return const Padding(
          padding: EdgeInsets.all(AppSpacing.xl),
          child: Center(child: CircularProgressIndicator()),
        );
      case DesktopLinkStatus.connected:
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.check_circle_rounded, color: AppColors.success, size: 56),
            const SizedBox(height: AppSpacing.md),
            Text(t.phoneConnected, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 18)),
            const SizedBox(height: AppSpacing.sm),
            Text(t.connectedBody, textAlign: TextAlign.center),
            if (link.unreachable) ...[
              const SizedBox(height: AppSpacing.sm),
              Text(t.serverUnreachable, style: const TextStyle(color: AppColors.danger)),
            ],
          ],
        );
      case DesktopLinkStatus.closed:
        return Text(
          link.closeReason == 'EXPIRED' ? t.codeExpired : t.connectionEnded(link.closeReason),
          key: const Key('mobileLinkClosed'),
        );
      case DesktopLinkStatus.off:
        final e = link.startError;
        return Text(e == null ? t.dialogBody : t.startFailed(e.message));
      case DesktopLinkStatus.waiting:
        final code = link.code!;
        final left = link.expiresAt == null ? 0 : link.expiresAt!.difference(DateTime.now()).inSeconds;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(t.dialogBody),
            const SizedBox(height: AppSpacing.md),
            Center(
              child: Container(
                color: Colors.white,
                padding: const EdgeInsets.all(AppSpacing.sm),
                child: QrImageView(
                  key: const Key('pairingQr'),
                  data: code.qrCode,
                  size: 220,
                  backgroundColor: Colors.white,
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              left > 0 ? t.expiresIn(left) : t.codeExpired,
              textAlign: TextAlign.center,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            Text(
              t.noTokenNote,
              textAlign: TextAlign.center,
              style: const TextStyle(color: AppColors.textSecondary, fontSize: 12),
            ),
            if (code.serverAddresses.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.md),
              Text(t.serverAddressTitle, style: const TextStyle(fontWeight: FontWeight.w700)),
              for (final a in code.serverAddresses)
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: SelectableText(a, key: Key('serverAddress-$a')),
                ),
            ],
            if (link.unreachable) ...[
              const SizedBox(height: AppSpacing.sm),
              Text(t.serverUnreachable, style: const TextStyle(color: AppColors.danger)),
            ],
          ],
        );
    }
  }
}
