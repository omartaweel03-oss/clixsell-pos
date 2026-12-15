import 'dart:typed_data';

import '../../models/product.dart';

/// Integration points for the NEXT phase (Gemini product identification by photo). NOTHING here calls
/// Gemini, holds an API key or invents results: [PhotoIdentification.available] is false and the
/// home screen shows "Identify by Photo" as not available.
///
/// Planned flow (see ClixSell_Gemini_Next_Phase_Readiness.txt):
///   capture photo ([ProductPhotoSource]) → backend `POST /api/ai/identify` (the backend holds the key;
///   the phone never does) → up to 5 [IdentificationCandidate]s matched to REAL products of the store →
///   the cashier picks one → the SAME confirmation screen and invoice transfer as a scanned barcode
///   (ConfirmProductPage + PhoneLink.send), or "not in the store" → a product request (later phase).
abstract final class PhotoIdentification {
  /// False in this build: no photo identification exists yet.
  static const bool available = false;

  /// At most this many suggestions will be shown.
  static const int maxCandidates = 5;
}

/// Takes the product photo (next phase: the camera app, compressed on the phone).
abstract class ProductPhotoSource {
  Future<Uint8List?> takePhoto();
}

/// One suggestion of the identification service, always a REAL product of the signed-in store.
class IdentificationCandidate {
  const IdentificationCandidate({
    required this.product,
    required this.confidence,
  });

  final Product product;

  /// 0..1 as reported by the service; shown as a hint, never as a decision.
  final double confidence;
}

/// The backend endpoint the next phase adds. Not implemented in this build.
abstract class ProductIdentificationApi {
  Future<List<IdentificationCandidate>> identify(Uint8List jpeg);
}
