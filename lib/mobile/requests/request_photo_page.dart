import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../l10n/ai_strings.dart';
import '../../theme/app_theme.dart';
import '../identify/product_photo.dart';

/// Takes ONE photo for a product request and returns it prepared (decoded, resized, re-encoded JPEG), or null
/// when the cashier cancels. Camera problems (permission denied, no camera) are shown; the request can always
/// be sent without a photo.
class RequestPhotoPage extends StatefulWidget {
  const RequestPhotoPage({
    super.key,
    required this.camera,
    this.prepare = preparePhotoInBackground,
  });

  final PhotoCamera camera;
  final Future<Uint8List?> Function(Uint8List original) prepare;

  @override
  State<RequestPhotoPage> createState() => _RequestPhotoPageState();
}

class _RequestPhotoPageState extends State<RequestPhotoPage> {
  bool _open = false;
  bool _busy = false;
  PhotoCameraProblem? _problem;

  @override
  void initState() {
    super.initState();
    _openCamera();
  }

  Future<void> _openCamera() async {
    setState(() => _problem = null);
    try {
      await widget.camera.open();
      if (mounted) setState(() => _open = true);
    } on PhotoCameraException catch (e) {
      if (mounted) setState(() => _problem = e.problem);
    } catch (_) {
      if (mounted) setState(() => _problem = PhotoCameraProblem.error);
    }
  }

  @override
  void dispose() {
    widget.camera.dispose();
    super.dispose();
  }

  Future<void> _capture() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final raw = await widget.camera.capture();
      final prepared = await widget.prepare(raw);
      if (!mounted) return;
      if (prepared == null) {
        setState(() {
          _busy = false;
          _problem = PhotoCameraProblem.error;
        });
        return;
      }
      Navigator.of(context).pop(prepared);
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _problem = PhotoCameraProblem.error;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AiStrings.of(context);
    final problem = _problem;
    return Scaffold(
      appBar: AppBar(title: Text(t.capture)),
      body: problem != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.xl),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.no_photography_outlined,
                      size: 48,
                      color: AppColors.textMuted,
                    ),
                    const SizedBox(height: AppSpacing.md),
                    Text(
                      problem == PhotoCameraProblem.permissionDenied
                          ? t.cameraDenied
                          : t.cameraUnavailable,
                      key: const Key('requestPhotoProblem'),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: AppSpacing.md),
                    OutlinedButton(
                      key: const Key('requestPhotoRetry'),
                      onPressed: _openCamera,
                      child: Text(t.retake),
                    ),
                    TextButton(
                      key: const Key('requestPhotoCancel'),
                      onPressed: () => Navigator.of(context).pop(),
                      child: Text(t.cancel),
                    ),
                  ],
                ),
              ),
            )
          : Column(
              children: [
                Expanded(
                  child: Container(
                    color: Colors.black,
                    width: double.infinity,
                    child: _open
                        ? Center(child: widget.camera.preview())
                        : const Center(child: CircularProgressIndicator()),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  child: SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      key: const Key('requestPhotoCapture'),
                      onPressed: _open && !_busy ? _capture : null,
                      icon: const Icon(Icons.camera_alt_rounded),
                      label: Text(t.capture),
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}
