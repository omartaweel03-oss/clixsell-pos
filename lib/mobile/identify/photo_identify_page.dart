import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../l10n/ai_strings.dart';
import '../../services/barcode_lookup_client.dart';
import '../../theme/app_theme.dart';
import '../confirm_product_page.dart';
import '../phone_link.dart';
import 'photo_identification.dart';
import 'product_photo.dart';
import '../requests/request_form_page.dart';
import '../../l10n/product_request_strings.dart';

enum _Step {
  opening,
  live,
  problem,
  preparing,
  review,
  sending,
  result,
  failed,
}

/// Photo → store server → up to 5 REAL products of this store → the cashier chooses → the usual
/// confirmation screen and invoice transfer. Nothing is added anywhere without that confirmation.
class PhotoIdentifyPage extends StatefulWidget {
  const PhotoIdentifyPage({
    super.key,
    required this.api,
    required this.camera,
    required this.lookup,
    required this.link,
    required this.onPair,
    required this.onScanBarcode,
    this.prepare = preparePhotoInBackground,
    this.maxImageBytes = 2000000,
    this.onRequestProduct,
  });

  /// Product requests switched on: "none of these" opens a request prefilled with what the AI read (the
  /// cashier checks and edits everything; the photo is attached only if they agree). Null = not offered.
  final Future<void> Function(RequestPrefill prefill)? onRequestProduct;

  final AiApi api;
  final PhotoCamera camera;
  final BarcodeLookupApi lookup;
  final PhoneLink link;
  final Future<void> Function() onPair;

  /// Opens the barcode scanner instead (this screen is closed first).
  final VoidCallback onScanBarcode;
  final Future<Uint8List?> Function(Uint8List original) prepare;
  final int maxImageBytes;

  @override
  State<PhotoIdentifyPage> createState() => _PhotoIdentifyPageState();
}

class _PhotoIdentifyPageState extends State<PhotoIdentifyPage>
    with WidgetsBindingObserver {
  _Step _step = _Step.opening;
  PhotoCameraProblem? _problem;
  bool _cameraOpen = false;
  Uint8List? _photo;
  String? _requestId;
  AiIdentifyResult? _result;
  String? _errorCode;
  int _generation = 0; // a cancelled request's late answer is ignored
  bool _choosing = false;
  String? _chooseError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _openCamera();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _generation++;
    _closeCamera();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // release the camera in the background; open it again on return if the live view was showing
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      if (_cameraOpen) _closeCamera();
    } else if (state == AppLifecycleState.resumed &&
        _step == _Step.live &&
        !_cameraOpen) {
      _openCamera();
    }
  }

  Future<void> _openCamera() async {
    setState(() {
      _step = _Step.opening;
      _problem = null;
    });
    try {
      await widget.camera.open();
      if (!mounted) {
        await widget.camera.dispose();
        return;
      }
      setState(() {
        _cameraOpen = true;
        _step = _Step.live;
      });
    } on PhotoCameraException catch (e) {
      if (!mounted) return;
      setState(() {
        _problem = e.problem;
        _step = _Step.problem;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _problem = PhotoCameraProblem.error;
        _step = _Step.problem;
      });
    }
  }

  void _closeCamera() {
    if (!_cameraOpen) return;
    _cameraOpen = false;
    widget.camera.dispose().catchError((_) {});
  }

  Future<void> _capture() async {
    if (_step != _Step.live) return;
    setState(() => _step = _Step.preparing);
    try {
      final raw = await widget.camera.capture();
      _closeCamera(); // the camera is not needed while reviewing / identifying
      final prepared = await widget.prepare(raw);
      if (!mounted) return;
      if (prepared == null || prepared.length > widget.maxImageBytes) {
        setState(() {
          _errorCode = 'IMAGE_INVALID';
          _step = _Step.failed;
        });
        return;
      }
      setState(() {
        _photo = prepared;
        _requestId = newPhotoRequestId(); // a new photo is a new request
        _step = _Step.review;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _errorCode = 'IMAGE_INVALID';
        _step = _Step.failed;
      });
    }
  }

  void _retake() {
    _generation++;
    setState(() {
      _photo = null;
      _result = null;
      _errorCode = null;
      _chooseError = null;
    });
    _openCamera();
  }

  /// Sends the photo; a retry of the same photo reuses its request id (the server answers it once).
  Future<void> _identify() async {
    final photo = _photo;
    final id = _requestId;
    if (photo == null || id == null) return;
    final gen = ++_generation;
    setState(() {
      _step = _Step.sending;
      _errorCode = null;
    });
    try {
      final r = await widget.api.identify(photo, id);
      if (!mounted || gen != _generation) return;
      setState(() {
        _result = r;
        _step = _Step.result;
      });
    } on ApiException catch (e) {
      if (!mounted || gen != _generation) return;
      setState(() {
        _errorCode = e.isNetworkError ? 'NETWORK_ERROR' : e.code;
        _step = _Step.failed;
      });
    } catch (_) {
      if (!mounted || gen != _generation) return;
      setState(() {
        _errorCode = 'AI_BAD_RESPONSE';
        _step = _Step.failed;
      });
    }
  }

  void _cancelSending() {
    _generation++;
    setState(() => _step = _Step.review);
  }

  /// None of the suggestions is the product (or there were none): close this screen, then the request form.
  void _requestNew() {
    final open = widget.onRequestProduct;
    final r = _result;
    if (open == null || r == null) return;
    final rec = r.recognition;
    final prefill = RequestPrefill(
      source: 'PHOTO_AI',
      name: rec.name,
      nameEn: rec.nameEn,
      brand: rec.brand,
      size: rec.size,
      flavor: rec.flavor,
      photo: _photo,
    );
    Navigator.of(context).pop();
    open(prefill);
  }

  void _scanInstead() {
    Navigator.of(context).pop();
    widget.onScanBarcode();
  }

  /// Fetches the chosen product fresh from the store (exact barcode) and opens the usual confirmation.
  Future<void> _choose(AiCandidate c) async {
    final t = AiStrings.of(context);
    final barcode = c.barcode;
    if (_choosing) return;
    if (barcode == null || barcode.isEmpty) {
      setState(() => _chooseError = t.productChanged);
      return;
    }
    setState(() {
      _choosing = true;
      _chooseError = null;
    });
    try {
      final r = await widget.lookup.lookup(barcode);
      if (!mounted) return;
      setState(() => _choosing = false);
      final p = r.product;
      if (p == null || p.id != c.productId.toString()) {
        setState(() => _chooseError = t.productChanged);
        return;
      }
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ConfirmProductPage(
            product: p,
            link: widget.link,
            onPair: widget.onPair,
          ),
        ),
      );
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _choosing = false;
        _chooseError = t.error(e.isNetworkError ? 'NETWORK_ERROR' : e.code);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AiStrings.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(_step == _Step.result ? t.resultsTitle : t.title),
      ),
      body: SafeArea(
        child: switch (_step) {
          _Step.opening => const Center(child: CircularProgressIndicator()),
          _Step.live => _live(t),
          _Step.problem => _message(
            key: const Key('photoCameraProblem'),
            icon: Icons.no_photography_outlined,
            text: _problem == PhotoCameraProblem.permissionDenied
                ? t.cameraDenied
                : t.cameraUnavailable,
            actions: [
              FilledButton(
                key: const Key('photoReopen'),
                onPressed: _openCamera,
                child: Text(t.tryAgain),
              ),
              OutlinedButton(
                onPressed: _scanInstead,
                child: Text(t.scanInstead),
              ),
            ],
          ),
          _Step.preparing => _progress(t.preparingPhoto, null, null),
          _Step.review => _review(t),
          _Step.sending => _progress(
            t.identifying,
            t.identifyingHint,
            OutlinedButton(
              key: const Key('photoCancelSending'),
              onPressed: _cancelSending,
              child: Text(t.cancel),
            ),
          ),
          _Step.result => _results(t, _result!),
          _Step.failed => _message(
            key: const Key('photoError'),
            icon: Icons.error_outline_rounded,
            color: AppColors.danger,
            text: t.error(_errorCode),
            actions: [
              if (_photo != null && _retryable(_errorCode))
                FilledButton(
                  key: const Key('photoRetry'),
                  onPressed: _identify,
                  child: Text(t.tryAgain),
                ),
              OutlinedButton(
                key: const Key('photoRetake'),
                onPressed: _retake,
                child: Text(t.retake),
              ),
              TextButton(
                key: const Key('photoScanInstead'),
                onPressed: _scanInstead,
                child: Text(t.scanInstead),
              ),
            ],
          ),
        },
      ),
    );
  }

  static bool _retryable(String? code) => switch (code) {
    'NETWORK_ERROR' ||
    'AI_TIMEOUT' ||
    'AI_UNAVAILABLE' ||
    'AI_BUSY' ||
    'AI_RATE_LIMITED' ||
    'AI_DUPLICATE_IN_PROGRESS' ||
    'AI_BAD_RESPONSE' => true,
    _ => false,
  };

  Widget _live(AiStrings t) => Column(
    children: [
      Expanded(
        child: Container(
          key: const Key('photoPreview'),
          color: Colors.black,
          width: double.infinity,
          child: Center(child: widget.camera.preview()),
        ),
      ),
      Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          children: [
            Text(t.photoHint, textAlign: TextAlign.center),
            const SizedBox(height: AppSpacing.sm),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const Key('photoCapture'),
                onPressed: _capture,
                icon: const Icon(Icons.camera_alt_rounded),
                label: Text(t.capture),
              ),
            ),
          ],
        ),
      ),
    ],
  );

  Widget _review(AiStrings t) => Column(
    children: [
      Expanded(
        child: Container(
          color: Colors.black,
          width: double.infinity,
          child: Image.memory(
            _photo!,
            key: const Key('photoReviewImage'),
            fit: BoxFit.contain,
            gaplessPlayback: true,
          ),
        ),
      ),
      Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          children: [
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const Key('photoUse'),
                onPressed: _identify,
                icon: const Icon(Icons.search_rounded),
                label: Text(t.usePhoto),
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: const Key('photoRetake'),
                    onPressed: _retake,
                    child: Text(t.retake),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: TextButton(
                    key: const Key('photoCancel'),
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(t.cancel),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    ],
  );

  Widget _progress(String title, String? hint, Widget? action) => Center(
    child: Padding(
      padding: const EdgeInsets.all(AppSpacing.xl),
      child: Column(
        key: const Key('photoBusy'),
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: AppSpacing.lg),
          Text(
            title,
            textAlign: TextAlign.center,
            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16),
          ),
          if (hint != null) ...[
            const SizedBox(height: AppSpacing.sm),
            Text(
              hint,
              textAlign: TextAlign.center,
              style: const TextStyle(color: AppColors.textSecondary),
            ),
          ],
          if (action != null) ...[
            const SizedBox(height: AppSpacing.lg),
            action,
          ],
        ],
      ),
    ),
  );

  Widget _message({
    required Key key,
    required IconData icon,
    required String text,
    required List<Widget> actions,
    Color color = AppColors.textMuted,
  }) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(AppSpacing.xl),
      child: Column(
        key: key,
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 48, color: color),
          const SizedBox(height: AppSpacing.md),
          Text(text, textAlign: TextAlign.center),
          const SizedBox(height: AppSpacing.lg),
          for (final a in actions)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: SizedBox(width: double.infinity, child: a),
            ),
        ],
      ),
    ),
  );

  Widget _results(AiStrings t, AiIdentifyResult r) {
    final summary = r.recognition.summary;
    final good = r.outcome == 'MATCHED' || r.outcome == 'AMBIGUOUS';
    return ListView(
      key: const Key('photoResults'),
      padding: const EdgeInsets.all(AppSpacing.md),
      children: [
        Container(
          key: Key('photoOutcome_${r.outcome}'),
          padding: const EdgeInsets.all(AppSpacing.md),
          decoration: BoxDecoration(
            color: good ? AppColors.infoSoft : AppColors.warningSoft,
            borderRadius: BorderRadius.circular(AppSpacing.radiusMd),
          ),
          child: Text(
            t.outcome(r.outcome),
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
        if (summary.isNotEmpty) ...[
          const SizedBox(height: AppSpacing.sm),
          Text(
            '${t.aiReadAs} ${t.iso(summary)}',
            key: const Key('photoReadAs'),
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: AppColors.textSecondary),
          ),
        ],
        if (_chooseError != null) ...[
          const SizedBox(height: AppSpacing.sm),
          Text(
            _chooseError!,
            key: const Key('photoChooseError'),
            style: const TextStyle(color: AppColors.danger),
          ),
        ],
        const SizedBox(height: AppSpacing.sm),
        for (final c in r.candidates) _candidate(t, c),
        if (r.candidates.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
            child: Text(
              '${t.aiMayBeWrong} ${t.scoreNote}',
              style: const TextStyle(color: AppColors.textMuted, fontSize: 12),
            ),
          ),
        if (widget.onRequestProduct != null &&
            r.outcome != 'NOT_A_PRODUCT') ...[
          const SizedBox(height: AppSpacing.sm),
          OutlinedButton.icon(
            key: const Key('photoRequestProduct'),
            onPressed: _requestNew,
            icon: const Icon(Icons.playlist_add_rounded),
            label: Text(ProductRequestStrings.of(context).noneOfThese),
          ),
        ],
        const SizedBox(height: AppSpacing.sm),
        OutlinedButton.icon(
          key: const Key('photoNew'),
          onPressed: _retake,
          icon: const Icon(Icons.photo_camera_outlined),
          label: Text(t.newPhoto),
        ),
        TextButton(
          key: const Key('photoScanInstead'),
          onPressed: _scanInstead,
          child: Text(t.scanInstead),
        ),
      ],
    );
  }

  Widget _candidate(AiStrings t, AiCandidate c) {
    final levelColor = switch (c.level) {
      'STRONG' => AppColors.success,
      'POSSIBLE' => AppColors.warning,
      _ => AppColors.textMuted,
    };
    return Card(
      key: Key('photoCandidate_${c.productId}'),
      margin: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: InkWell(
        onTap: _choosing ? null : () => _choose(c),
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      c.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 15,
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Text(
                    t.price(c.sellingPrice),
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.xs),
              Wrap(
                spacing: AppSpacing.sm,
                runSpacing: AppSpacing.xs,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    t.level(c.level),
                    style: TextStyle(
                      color: levelColor,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Text(t.matchScore(c.score)),
                  Text(
                    t.stock(c.quantity),
                    style: TextStyle(
                      color: c.quantity <= 0
                          ? AppColors.danger
                          : AppColors.textSecondary,
                    ),
                  ),
                  if (c.barcode != null)
                    Text(
                      t.iso(c.barcode!),
                      style: const TextStyle(color: AppColors.textMuted),
                    ),
                ],
              ),
              for (final x in c.conflicts)
                Text(
                  '⚠ ${t.reason(x)}',
                  style: const TextStyle(color: AppColors.danger, fontSize: 12),
                ),
              if (c.reasons.isNotEmpty)
                Text(
                  c.reasons.map(t.reason).join(' · '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: TextButton(
                  key: Key('photoChoose_${c.productId}'),
                  onPressed: _choosing ? null : () => _choose(c),
                  child: Text(t.choose),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
