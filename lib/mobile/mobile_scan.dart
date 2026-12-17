import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/pos_link_strings.dart';
import '../l10n/product_request_strings.dart';
import '../services/barcode_lookup_client.dart';
import '../services/pos_link_client.dart' show isPairingCode;
import '../theme/app_theme.dart';
import 'camera/scanner_camera.dart';
import 'confirm_product_page.dart';
import 'phone_link.dart';

/// Shared camera screen: starts the camera when shown, stops it when hidden or when the app goes to
/// the background, and shows the camera problems (permission denied, no camera) with a way back.
class _CameraView extends StatefulWidget {
  const _CameraView({
    required this.camera,
    required this.onCode,
    required this.overlayHint,
  });

  final ScannerCamera camera;
  final void Function(ScannedCode code) onCode;
  final String overlayHint;

  @override
  State<_CameraView> createState() => _CameraViewState();
}

class _CameraViewState extends State<_CameraView> with WidgetsBindingObserver {
  int _attempt = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _start();
  }

  Future<void> _start() async {
    try {
      await widget.camera.start();
    } catch (_) {
      // shown by the preview's problem view
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      widget.camera.stop().catchError((_) {});
    } else if (state == AppLifecycleState.resumed) {
      _start();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.camera.dispose().catchError((_) {});
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = PosLinkStrings.of(context);
    return KeyedSubtree(
      key: ValueKey(_attempt),
      child: widget.camera.preview(
        onCode: widget.onCode,
        overlay: _ScanFrame(hint: widget.overlayHint),
        onProblem: (context, problem) => Container(
          key: Key('cameraProblem-${problem.name}'),
          color: AppColors.sidebar,
          padding: const EdgeInsets.all(AppSpacing.lg),
          alignment: Alignment.center,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.no_photography_outlined,
                color: Colors.white,
                size: 48,
              ),
              const SizedBox(height: AppSpacing.md),
              Text(
                switch (problem) {
                  CameraProblem.permissionDenied => t.cameraDenied,
                  CameraProblem.unavailable => t.cameraUnavailable,
                  CameraProblem.error => t.cameraError,
                },
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white),
              ),
              const SizedBox(height: AppSpacing.md),
              FilledButton(
                key: const Key('cameraRetry'),
                onPressed: () async {
                  await widget.camera.stop().catchError((_) {});
                  setState(() => _attempt++);
                  await _start();
                },
                child: Text(t.retry),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ScanFrame extends StatelessWidget {
  const _ScanFrame({required this.hint});

  final String hint;

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      Center(
        child: Container(
          width: 260,
          height: 160,
          decoration: BoxDecoration(
            border: Border.all(color: Colors.white, width: 3),
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      ),
      Positioned(
        left: 16,
        right: 16,
        bottom: 24,
        child: Text(
          hint,
          textAlign: TextAlign.center,
          style: const TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.w600,
            shadows: [Shadow(blurRadius: 4)],
          ),
        ),
      ),
    ],
  );
}

/// Scan a product barcode → look it up in the store's inventory → confirm and send.
class ProductScanPage extends StatefulWidget {
  const ProductScanPage({
    super.key,
    required this.camera,
    required this.lookup,
    required this.link,
    required this.onPair,
    this.onRequestProduct,
  });

  final ScannerCamera camera;
  final BarcodeLookupApi lookup;
  final PhoneLink link;
  final Future<void> Function() onPair;

  /// Product requests switched on: an unknown barcode can be sent to the manager (null = not offered).
  final Future<void> Function(String barcode)? onRequestProduct;

  @override
  State<ProductScanPage> createState() => _ProductScanPageState();
}

class _ProductScanPageState extends State<ProductScanPage> {
  bool _busy = false;
  String? _message;

  /// The last code that was NOT found (offered as a product request).
  String? _unknownCode;
  String? _lastCode;
  DateTime _lastAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// One code at a time; the same code again within 2 s (the camera still sees it) is ignored.
  Future<void> _onCode(ScannedCode code) async {
    if (_busy || !mounted) return;
    final now = DateTime.now();
    if (code.value == _lastCode &&
        now.difference(_lastAt) < const Duration(seconds: 2)) {
      return;
    }
    _lastCode = code.value;
    _lastAt = now;
    await _lookup(code.value, code.format);
  }

  Future<void> _lookup(String value, String? format) async {
    final t = PosLinkStrings.of(context);
    // a pairing code is never looked up as a product
    if (isPairingCode(value)) {
      setState(() => _message = t.notFound(value));
      return;
    }
    setState(() {
      _busy = true;
      _message = t.lookingUp;
      _unknownCode = null;
    });
    try {
      final r = await widget.lookup.lookup(value, format: format);
      if (!mounted) return;
      if (r.found) {
        setState(() {
          _busy = false;
          _message = null;
        });
        await widget.camera.stop().catchError((_) {});
        if (!mounted) return;
        await Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => ConfirmProductPage(
              product: r.product!,
              link: widget.link,
              onPair: widget.onPair,
            ),
          ),
        );
        if (!mounted) return;
        _lastAt =
            DateTime.now(); // the product just handled is still in front of the camera
        await widget.camera.start().catchError((_) {});
        return;
      }
      setState(() {
        _busy = false;
        _message = r.invalid
            ? t.invalidBarcode(r.scannedCode)
            : t.notFound(r.scannedCode);
        _unknownCode = r.invalid ? null : r.scannedCode;
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _message = e.isNetworkError ? t.serverOffline : t.sendError(e.code);
      });
    }
  }

  Future<void> _requestUnknown() async {
    final code = _unknownCode;
    final open = widget.onRequestProduct;
    if (code == null || open == null) return;
    await widget.camera.stop().catchError((_) {});
    await open(code);
    if (!mounted) return;
    _lastAt = DateTime.now();
    await widget.camera.start().catchError((_) {});
  }

  Future<void> _typeBarcode() async {
    final code = await showDialog<String>(
      context: context,
      builder: (_) => const _ManualBarcodeDialog(),
    );
    if (code == null || code.trim().isEmpty || !mounted) return;
    await _lookup(code.trim(), null);
  }

  @override
  Widget build(BuildContext context) {
    final t = PosLinkStrings.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(t.scanTitle),
        actions: [
          IconButton(
            key: const Key('torchButton'),
            tooltip: t.flash,
            onPressed: () => widget.camera.toggleTorch().catchError((_) {}),
            icon: const Icon(Icons.flashlight_on_outlined),
          ),
          IconButton(
            key: const Key('manualBarcode'),
            tooltip: t.manualEntry,
            onPressed: _busy ? null : _typeBarcode,
            icon: const Icon(Icons.keyboard_alt_outlined),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: _CameraView(
              camera: widget.camera,
              onCode: _onCode,
              overlayHint: t.scanHint,
            ),
          ),
          if (_message != null)
            Container(
              width: double.infinity,
              color: AppColors.surface,
              padding: const EdgeInsets.all(AppSpacing.md),
              child: Row(
                children: [
                  if (_busy)
                    const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  if (_busy) const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Text(_message!, key: const Key('scanMessage')),
                  ),
                  if (!_busy &&
                      _unknownCode != null &&
                      widget.onRequestProduct != null)
                    TextButton(
                      key: const Key('scanRequestProduct'),
                      onPressed: _requestUnknown,
                      child: Text(
                        ProductRequestStrings.of(context).requestThisProduct,
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Scan the desktop's pairing QR code.
class PairingScanPage extends StatefulWidget {
  const PairingScanPage({super.key, required this.camera, required this.link});

  final ScannerCamera camera;
  final PhoneLink link;

  @override
  State<PairingScanPage> createState() => _PairingScanPageState();
}

class _PairingScanPageState extends State<PairingScanPage> {
  bool _busy = false;
  String? _error;

  Future<void> _onCode(ScannedCode code) async {
    if (_busy || !mounted) return;
    final t = PosLinkStrings.of(context);
    if (!isPairingCode(code.value)) {
      setState(() => _error = t.notAPairingCode);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final err = await widget.link.pair(code.value);
    if (!mounted) return;
    if (err == null) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _busy = false;
      _error = err == 'NETWORK_ERROR' ? t.serverOffline : t.pairError(err);
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = PosLinkStrings.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(t.pairTitle)),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(AppSpacing.md),
            child: Text(t.pairHint),
          ),
          Expanded(
            child: _CameraView(
              camera: widget.camera,
              onCode: _onCode,
              overlayHint: t.pairHint,
            ),
          ),
          if (_busy || _error != null)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(AppSpacing.md),
              child: Text(
                _busy ? t.pairing : _error!,
                key: const Key('pairMessage'),
                style: TextStyle(color: _busy ? null : AppColors.danger),
              ),
            ),
        ],
      ),
    );
  }
}

/// Typing the barcode when the camera cannot read it (it owns its text field controller).
class _ManualBarcodeDialog extends StatefulWidget {
  const _ManualBarcodeDialog();

  @override
  State<_ManualBarcodeDialog> createState() => _ManualBarcodeDialogState();
}

class _ManualBarcodeDialogState extends State<_ManualBarcodeDialog> {
  final _ctl = TextEditingController();

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = PosLinkStrings.of(context);
    return AlertDialog(
      title: Text(t.manualEntry),
      content: Directionality(
        textDirection: TextDirection.ltr,
        child: TextField(
          key: const Key('manualBarcodeField'),
          controller: _ctl,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(labelText: t.barcode),
          onSubmitted: (v) => Navigator.of(context).pop(v),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(t.close),
        ),
        FilledButton(
          key: const Key('manualBarcodeSearch'),
          onPressed: () => Navigator.of(context).pop(_ctl.text),
          child: Text(t.search),
        ),
      ],
    );
  }
}
