import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:image/image.dart' as img;

/// Why the photo camera is not showing.
enum PhotoCameraProblem { permissionDenied, unavailable, error }

class PhotoCameraException implements Exception {
  const PhotoCameraException(this.problem);
  final PhotoCameraProblem problem;
}

/// The phone camera for one product photo (still image, no audio). Opened by the photo screen and
/// released ([dispose]) when the screen closes or the app goes to the background, so the barcode
/// scanner can use the camera again.
abstract class PhotoCamera {
  /// Opens the back camera; throws [PhotoCameraException].
  Future<void> open();

  /// The live preview (only after [open] succeeded).
  Widget preview();

  /// Takes one photo and returns the camera's JPEG bytes (the temporary file is deleted).
  Future<Uint8List> capture();

  Future<void> dispose();
}

typedef PhotoCameraFactory = PhotoCamera Function();

/// The real camera: the `camera` plugin (CameraX on Android).
class DevicePhotoCamera implements PhotoCamera {
  CameraController? _controller;

  @override
  Future<void> open() async {
    try {
      final cams = await availableCameras();
      if (cams.isEmpty) {
        throw const PhotoCameraException(PhotoCameraProblem.unavailable);
      }
      final back = cams.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => cams.first,
      );
      final c = CameraController(
        back,
        ResolutionPreset
            .high, // ~1280x720..1920x1080: enough to read a label, small to send
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.jpeg,
      );
      _controller = c;
      await c.initialize();
      await c.setFlashMode(FlashMode.off).catchError((_) {});
    } on CameraException catch (e) {
      await dispose();
      throw PhotoCameraException(switch (e.code) {
        'CameraAccessDenied' ||
        'CameraAccessDeniedWithoutPrompt' ||
        'CameraAccessRestricted' ||
        'cameraPermission' => PhotoCameraProblem.permissionDenied,
        _ => PhotoCameraProblem.error,
      });
    }
  }

  @override
  Widget preview() {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return const SizedBox.shrink();
    return CameraPreview(c);
  }

  @override
  Future<Uint8List> capture() async {
    final c = _controller;
    if (c == null || !c.value.isInitialized) {
      throw const PhotoCameraException(PhotoCameraProblem.error);
    }
    try {
      final file = await c.takePicture();
      final bytes = await file.readAsBytes();
      // the plugin writes the photo to the app's cache: delete it at once (only bytes in memory remain)
      try {
        await File(file.path).delete();
      } catch (_) {}
      return bytes;
    } on CameraException {
      throw const PhotoCameraException(PhotoCameraProblem.error);
    }
  }

  @override
  Future<void> dispose() async {
    final c = _controller;
    _controller = null;
    await c?.dispose();
  }
}

/// Longest side of the photo that is sent (the server re-checks and re-encodes too).
const int maxPhotoSide = 1024;

/// Turns the camera's photo into the upload: decoded, rotated upright (EXIF orientation baked in),
/// shrunk to [maxPhotoSide], and re-encoded as JPEG with NO metadata (EXIF incl. GPS location, camera
/// model and time are dropped). Returns null for an unreadable image.
Uint8List? preparePhoto(Uint8List original) {
  final decoded = img.decodeImage(original);
  if (decoded == null) return null;
  var out = img.bakeOrientation(decoded);
  final longest = out.width > out.height ? out.width : out.height;
  if (longest > maxPhotoSide) {
    out = out.width >= out.height
        ? img.copyResize(
            out,
            width: maxPhotoSide,
            interpolation: img.Interpolation.average,
          )
        : img.copyResize(
            out,
            height: maxPhotoSide,
            interpolation: img.Interpolation.average,
          );
  }
  out.exif = img.ExifData(); // nothing of the original metadata is written
  out.iccProfile = null;
  out.textData = null;
  return img.encodeJpg(out, quality: 85);
}

/// [preparePhoto] off the UI thread.
Future<Uint8List?> preparePhotoInBackground(Uint8List original) =>
    compute(preparePhoto, original);
