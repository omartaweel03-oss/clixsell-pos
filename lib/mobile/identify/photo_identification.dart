import 'dart:math';
import 'dart:typed_data';

import '../../services/api_http.dart';

/// Photo product identification (Android companion). The phone never talks to an AI service and never
/// holds an AI key: it sends the photo to the STORE SERVER (`POST /api/ai/identify`), which owns the key,
/// asks the AI for a description and matches it against this store's real products. The phone only
/// shows those real products (database price and stock); the cashier chooses one and the normal
/// confirmation screen and invoice transfer take over.
abstract final class PhotoIdentification {
  /// The server never returns more; the phone never adds any.
  static const int maxCandidates = 5;
}

/// `GET /api/ai/status`.
class AiStatus {
  const AiStatus({
    required this.available,
    required this.state,
    this.model,
    this.maxImageBytes = 2000000,
  });

  /// [state] is READY, NOT_CONFIGURED, DISABLED, KEY_REFUSED or TEMPORARILY_UNAVAILABLE (from the server),
  /// or, on the phone side, UNSUPPORTED_SERVER (older server without the endpoint) or OFFLINE.
  final bool available;
  final String state;
  final String? model;
  final int maxImageBytes;

  factory AiStatus.fromJson(Map<String, dynamic> j) => AiStatus(
    available: j['available'] == true,
    state: (j['state'] as String?) ?? 'UNKNOWN',
    model: j['model'] as String?,
    maxImageBytes: (j['maxImageBytes'] as num?)?.toInt() ?? 2000000,
  );
}

/// One suggestion: always a REAL product of the signed-in store (values from its database).
class AiCandidate {
  const AiCandidate({
    required this.productId,
    required this.name,
    required this.barcode,
    required this.sellingPrice,
    required this.quantity,
    required this.score,
    required this.level,
    this.category,
    this.reasons = const [],
    this.conflicts = const [],
  });

  final int productId;
  final String name;
  final String? barcode;
  final String? category;
  final double sellingPrice;
  final int quantity;

  /// 0..100 ranking score (100 = same barcode); not a probability.
  final int score;

  /// STRONG, POSSIBLE or WEAK.
  final String level;
  final List<String> reasons;
  final List<String> conflicts;

  factory AiCandidate.fromJson(Map<String, dynamic> j) => AiCandidate(
    productId: (j['productId'] as num).toInt(),
    name: j['name'] as String,
    barcode: j['barcode'] as String?,
    category: j['category'] as String?,
    sellingPrice: (j['sellingPrice'] as num).toDouble(),
    quantity: (j['quantity'] as num).toInt(),
    score: (j['score'] as num).toInt(),
    level: (j['level'] as String?) ?? 'WEAK',
    reasons: _strings(j['reasons']),
    conflicts: _strings(j['conflicts']),
  );
}

/// What the AI read (untrusted text, shown as plain text only).
class AiRecognition {
  const AiRecognition({
    this.name,
    this.nameEn,
    this.brand,
    this.size,
    this.flavor,
  });

  final String? name;
  final String? nameEn;
  final String? brand;
  final String? size;
  final String? flavor;

  /// "Name · Brand · Size" (empty parts skipped).
  String get summary {
    final n = name ?? nameEn;
    final b = brand;
    return [
      n,
      if (b != null && !(n ?? '').toLowerCase().contains(b.toLowerCase())) b,
      size,
      flavor,
    ].whereType<String>().where((s) => s.trim().isNotEmpty).join(' · ');
  }

  factory AiRecognition.fromJson(Map<String, dynamic>? j) => j == null
      ? const AiRecognition()
      : AiRecognition(
          name: j['name'] as String?,
          nameEn: j['nameEn'] as String?,
          brand: j['brand'] as String?,
          size: j['size'] as String?,
          flavor: j['flavor'] as String?,
        );
}

/// `POST /api/ai/identify`.
class AiIdentifyResult {
  const AiIdentifyResult({
    required this.requestId,
    required this.outcome,
    required this.recognition,
    required this.candidates,
  });

  final String requestId;

  /// MATCHED, AMBIGUOUS, NO_MATCH, INSUFFICIENT_INFO or NOT_A_PRODUCT.
  final String outcome;
  final AiRecognition recognition;
  final List<AiCandidate> candidates;

  factory AiIdentifyResult.fromJson(Map<String, dynamic> j) => AiIdentifyResult(
    requestId: j['requestId'] as String,
    outcome: j['outcome'] as String,
    recognition: AiRecognition.fromJson(
      j['recognition'] as Map<String, dynamic>?,
    ),
    candidates: ((j['candidates'] as List?) ?? const [])
        .cast<Map<String, dynamic>>()
        .map(AiCandidate.fromJson)
        .take(PhotoIdentification.maxCandidates)
        .toList(),
  );
}

List<String> _strings(Object? v) =>
    v is List ? v.whereType<String>().toList() : const [];

abstract class AiApi {
  Future<AiStatus> status();

  /// [clientRequestId] is the same for retries of the same photo (the server then answers once).
  Future<AiIdentifyResult> identify(Uint8List jpeg, String clientRequestId);
}

class AiApiClient implements AiApi {
  AiApiClient(this._http);

  final ApiHttp _http;

  /// The server may retry the AI once and try a fallback model (up to ~35 s in the worst case).
  static const identifyTimeout = Duration(seconds: 45);

  @override
  Future<AiStatus> status() async {
    try {
      final j = await _http.get('/ai/status') as Map<String, dynamic>;
      return AiStatus.fromJson(j);
    } on ApiException catch (e) {
      if (e.isNetworkError) {
        return const AiStatus(available: false, state: 'OFFLINE');
      }
      if (e.isNotFound || e.statusCode == 405) {
        return const AiStatus(available: false, state: 'UNSUPPORTED_SERVER');
      }
      rethrow;
    }
  }

  @override
  Future<AiIdentifyResult> identify(
    Uint8List jpeg,
    String clientRequestId,
  ) async {
    final j =
        await _http.postFile(
              '/ai/identify',
              field: 'image',
              bytes: jpeg,
              filename: 'product.jpg',
              fields: {'clientRequestId': clientRequestId},
              timeout: identifyTimeout,
            )
            as Map<String, dynamic>;
    return AiIdentifyResult.fromJson(j);
  }
}

/// A random id for one photo (8–64 of [A-Za-z0-9_-], as the server requires).
String newPhotoRequestId([Random? random]) {
  final r = random ?? Random.secure();
  const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
  return 'ph-${List.generate(20, (_) => chars[r.nextInt(chars.length)]).join()}';
}
