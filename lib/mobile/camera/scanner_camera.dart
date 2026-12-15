import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

/// One code read by the live camera.
class ScannedCode {
  const ScannedCode(this.value, this.format);

  /// The decoded value, exactly as read (never changed here).
  final String value;

  /// EAN_13, EAN_8, UPC_A, UPC_E, CODE_128 (the backend's names) or QR_CODE (pairing only).
  final String format;
}

/// Why the live camera is not showing.
enum CameraProblem { permissionDenied, unavailable, error }

/// What the camera reads. Product barcodes and pairing codes never mix: the product scanner reads
/// retail 1D symbologies only, the pairing scanner QR codes only.
enum ScanMode { productBarcode, pairingQr }

/// The phone camera (Android companion): a live preview that decodes on the device (Google ML Kit
/// through mobile_scanner, bundled model, no internet needed). Reused from AI Product Identification
/// Phase 1; taking product photos moves to the Gemini phase.
abstract class ScannerCamera {
  /// True where this camera works: the Android app (not web / desktop).
  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// [overlay] (the scan frame) is drawn over the live picture only. When the camera cannot be used,
  /// [onProblem]'s view is shown alone.
  Widget preview({
    required void Function(ScannedCode code) onCode,
    required Widget Function(BuildContext context, CameraProblem problem)
    onProblem,
    Widget? overlay,
  });

  Future<void> start();
  Future<void> stop();
  Future<void> toggleTorch();
  Future<void> dispose();
}

/// Retail symbologies only: EAN-13, EAN-8, UPC-A, UPC-E, Code 128.
const retailFormats = <BarcodeFormat>[
  BarcodeFormat.ean13,
  BarcodeFormat.ean8,
  BarcodeFormat.upcA,
  BarcodeFormat.upcE,
  BarcodeFormat.code128,
];

/// The backend's name of a symbology read in [mode]; null = ignored in that mode.
@visibleForTesting
String? formatName(BarcodeFormat f, ScanMode mode) => switch ((mode, f)) {
  (ScanMode.productBarcode, BarcodeFormat.ean13) => 'EAN_13',
  (ScanMode.productBarcode, BarcodeFormat.ean8) => 'EAN_8',
  (ScanMode.productBarcode, BarcodeFormat.upcA) => 'UPC_A',
  (ScanMode.productBarcode, BarcodeFormat.upcE) => 'UPC_E',
  (ScanMode.productBarcode, BarcodeFormat.code128) => 'CODE_128',
  (ScanMode.pairingQr, BarcodeFormat.qrCode) => 'QR_CODE',
  _ => null,
};

/// The real camera: mobile_scanner 7 (CameraX + bundled ML Kit barcode model).
class DeviceScannerCamera implements ScannerCamera {
  DeviceScannerCamera(this.mode)
    : _scanner = MobileScannerController(
        autoStart: false,
        formats: mode == ScanMode.pairingQr
            ? const [BarcodeFormat.qrCode]
            : retailFormats,
        // The same code is reported once until another code is seen; the screen also ignores codes
        // while a lookup is running.
        detectionSpeed: DetectionSpeed.noDuplicates,
      );

  final ScanMode mode;
  final MobileScannerController _scanner;

  @override
  Widget preview({
    required void Function(ScannedCode code) onCode,
    required Widget Function(BuildContext context, CameraProblem problem)
    onProblem,
    Widget? overlay,
  }) => MobileScanner(
    controller: _scanner,
    // mobile_scanner builds the overlay only while there is no error.
    overlayBuilder: overlay == null ? null : (_, _) => overlay,
    onDetect: (capture) {
      for (final b in capture.barcodes) {
        final value = b.rawValue;
        final format = formatName(b.format, mode);
        if (value != null && value.isNotEmpty && format != null) {
          onCode(ScannedCode(value, format));
          return;
        }
      }
    },
    errorBuilder: (context, e) => onProblem(context, switch (e.errorCode) {
      MobileScannerErrorCode.permissionDenied => CameraProblem.permissionDenied,
      MobileScannerErrorCode.unsupported => CameraProblem.unavailable,
      _ => CameraProblem.error,
    }),
  );

  @override
  Future<void> start() => _scanner.start();

  @override
  Future<void> stop() => _scanner.stop();

  @override
  Future<void> toggleTorch() => _scanner.toggleTorch();

  @override
  Future<void> dispose() => _scanner.dispose();
}
