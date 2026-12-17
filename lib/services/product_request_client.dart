import 'dart:math';
import 'dart:typed_data';

import 'api_http.dart';

/// Product requests (store server V11, `/api/product-requests`). A cashier who meets a product that is not in the
/// store asks the manager to add it; the manager decides on the desktop. A request is NEVER a product, a price, a
/// stock quantity or a purchase order: only the Store Admin's approval creates the product (with the price and
/// stock the manager enters). Requests are a different thing from Guardian purchase orders.

/// `GET /api/product-requests/status`, or what the phone concluded when the server could not say.
class ProductRequestsAvailability {
  const ProductRequestsAvailability({
    required this.state,
    this.canReview = false,
    this.maxImageBytes = 1572864,
  });

  /// ENABLED, DISABLED (the store has not switched the feature on), OUTDATED_SERVER (a store server without
  /// the feature), OFFLINE (the store server could not be reached on the local network) or ERROR.
  final String state;
  final bool canReview;
  final int maxImageBytes;

  bool get enabled => state == 'ENABLED';
}

class ProductRequestSummary {
  const ProductRequestSummary({
    required this.requestId,
    required this.status,
    required this.version,
    required this.source,
    required this.suggestedName,
    required this.hasImage,
    required this.requestedBy,
    required this.createdAt,
    this.suggestedNameEn,
    this.suggestedBrand,
    this.suggestedSize,
    this.barcode,
    this.requestedByName,
    this.decidedAt,
    this.decisionNote,
    this.createdProductId,
  });

  final int requestId;

  /// PENDING, APPROVED, REJECTED or CANCELED.
  final String status;
  final int version;

  /// PHOTO_AI, BARCODE_SCAN or MANUAL.
  final String source;
  final String suggestedName;
  final String? suggestedNameEn;
  final String? suggestedBrand;
  final String? suggestedSize;
  final String? barcode;
  final bool hasImage;
  final int requestedBy;
  final String? requestedByName;
  final String createdAt;
  final String? decidedAt;
  final String? decisionNote;
  final int? createdProductId;

  bool get isPending => status == 'PENDING';

  factory ProductRequestSummary.fromJson(Map<String, dynamic> j) =>
      ProductRequestSummary(
        requestId: (j['requestId'] as num).toInt(),
        status: j['status'] as String,
        version: (j['version'] as num).toInt(),
        source: (j['source'] as String?) ?? 'MANUAL',
        suggestedName: (j['suggestedName'] as String?) ?? '',
        suggestedNameEn: j['suggestedNameEn'] as String?,
        suggestedBrand: j['suggestedBrand'] as String?,
        suggestedSize: j['suggestedSize'] as String?,
        barcode: j['barcode'] as String?,
        hasImage: j['hasImage'] == true,
        requestedBy: (j['requestedBy'] as num?)?.toInt() ?? 0,
        requestedByName: j['requestedByName'] as String?,
        createdAt: (j['createdAt'] as String?) ?? '',
        decidedAt: j['decidedAt'] as String?,
        decisionNote: j['decisionNote'] as String?,
        createdProductId: (j['createdProductId'] as num?)?.toInt(),
      );
}

class ProductRequestEvent {
  const ProductRequestEvent({
    required this.action,
    required this.actorName,
    required this.createdAt,
  });

  final String action;
  final String actorName;
  final String createdAt;

  factory ProductRequestEvent.fromJson(Map<String, dynamic> j) =>
      ProductRequestEvent(
        action: j['action'] as String,
        actorName: (j['actorName'] as String?) ?? '',
        createdAt: (j['createdAt'] as String?) ?? '',
      );
}

/// A REAL product of the store (database values).
class RequestProductInfo {
  const RequestProductInfo({
    required this.productId,
    required this.name,
    required this.barcode,
    required this.sellingPrice,
    required this.quantity,
  });

  final int productId;
  final String name;
  final String? barcode;
  final double sellingPrice;
  final int quantity;

  factory RequestProductInfo.fromJson(Map<String, dynamic> j) =>
      RequestProductInfo(
        productId: (j['productId'] as num).toInt(),
        name: j['name'] as String,
        barcode: j['barcode'] as String?,
        sellingPrice: (j['sellingPrice'] as num).toDouble(),
        quantity: (j['quantity'] as num).toInt(),
      );
}

/// A store product that LOOKS like the request: a warning for the manager, never a decision.
class SimilarProduct {
  const SimilarProduct({
    required this.productId,
    required this.name,
    required this.score,
    required this.level,
    this.barcode,
    this.reasons = const [],
    this.conflicts = const [],
  });

  final int productId;
  final String name;
  final String? barcode;
  final int score;
  final String level;
  final List<String> reasons;
  final List<String> conflicts;

  factory SimilarProduct.fromJson(Map<String, dynamic> j) => SimilarProduct(
    productId: (j['productId'] as num).toInt(),
    name: j['name'] as String,
    barcode: j['barcode'] as String?,
    score: (j['score'] as num).toInt(),
    level: (j['level'] as String?) ?? 'WEAK',
    reasons: _strings(j['reasons']),
    conflicts: _strings(j['conflicts']),
  );
}

class ProductRequestDetail {
  const ProductRequestDetail({
    required this.request,
    this.suggestedCategory,
    this.suggestedFlavor,
    this.note,
    this.businessDate,
    this.decidedByName,
    this.events = const [],
    this.product,
    this.productStillExists = false,
    this.similarProducts = const [],
    this.sameBarcodeProducts = const [],
  });

  final ProductRequestSummary request;
  final String? suggestedCategory;
  final String? suggestedFlavor;
  final String? note;
  final String? businessDate;
  final String? decidedByName;
  final List<ProductRequestEvent> events;
  final RequestProductInfo? product;
  final bool productStillExists;
  final List<SimilarProduct> similarProducts;
  final List<RequestProductInfo> sameBarcodeProducts;

  factory ProductRequestDetail.fromJson(Map<String, dynamic> j) =>
      ProductRequestDetail(
        request: ProductRequestSummary.fromJson(
          j['request'] as Map<String, dynamic>,
        ),
        suggestedCategory: j['suggestedCategory'] as String?,
        suggestedFlavor: j['suggestedFlavor'] as String?,
        note: j['note'] as String?,
        businessDate: j['businessDate'] as String?,
        decidedByName: j['decidedByName'] as String?,
        events: _list(j['events'], ProductRequestEvent.fromJson),
        product: j['product'] == null
            ? null
            : RequestProductInfo.fromJson(j['product'] as Map<String, dynamic>),
        productStillExists: j['productStillExists'] == true,
        similarProducts: _list(j['similarProducts'], SimilarProduct.fromJson),
        sameBarcodeProducts: _list(
          j['sameBarcodeProducts'],
          RequestProductInfo.fromJson,
        ),
      );
}

class ProductRequestPage {
  const ProductRequestPage({
    required this.items,
    required this.page,
    required this.size,
    required this.total,
  });

  final List<ProductRequestSummary> items;
  final int page;
  final int size;
  final int total;

  bool get hasMore => (page + 1) * size < total;

  factory ProductRequestPage.fromJson(Map<String, dynamic> j) =>
      ProductRequestPage(
        items: _list(j['items'], ProductRequestSummary.fromJson),
        page: (j['page'] as num).toInt(),
        size: (j['size'] as num).toInt(),
        total: (j['total'] as num).toInt(),
      );
}

/// What the cashier sends. Only description fields: no price, cost, stock, supplier or status exists here.
class ProductRequestDraft {
  const ProductRequestDraft({
    required this.clientRequestId,
    required this.name,
    required this.source,
    this.nameEn,
    this.brand,
    this.size,
    this.flavor,
    this.barcode,
    this.note,
  });

  /// Chosen ONCE per request on the phone and kept until the server confirmed it: a retry after a timeout
  /// sends the same id, so the server answers with the request it already stored instead of a second one.
  final String clientRequestId;
  final String name;
  final String source;
  final String? nameEn;
  final String? brand;
  final String? size;
  final String? flavor;
  final String? barcode;
  final String? note;

  Map<String, String> toFields() => {
    'clientRequestId': clientRequestId,
    'name': name,
    'source': source,
    if (_has(nameEn)) 'nameEn': nameEn!.trim(),
    if (_has(brand)) 'brand': brand!.trim(),
    if (_has(size)) 'size': size!.trim(),
    if (_has(flavor)) 'flavor': flavor!.trim(),
    if (_has(barcode)) 'barcode': barcode!.trim(),
    if (_has(note)) 'note': note!.trim(),
  };

  Map<String, dynamic> toJson() => toFields();

  static ProductRequestDraft? fromJson(Map<String, dynamic> j) {
    final id = j['clientRequestId'];
    final name = j['name'];
    final source = j['source'];
    if (id is! String || name is! String || source is! String) return null;
    return ProductRequestDraft(
      clientRequestId: id,
      name: name,
      source: source,
      nameEn: j['nameEn'] as String?,
      brand: j['brand'] as String?,
      size: j['size'] as String?,
      flavor: j['flavor'] as String?,
      barcode: j['barcode'] as String?,
      note: j['note'] as String?,
    );
  }

  static bool _has(String? s) => s != null && s.trim().isNotEmpty;

  /// A new random id (letters, digits, '-'; 8-64 characters as the server requires).
  static String newClientId([Random? random]) {
    final r = random ?? Random.secure();
    const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final b = StringBuffer('pr-');
    for (var i = 0; i < 24; i++) {
      b.write(chars[r.nextInt(chars.length)]);
    }
    return b.toString();
  }
}

/// Manager's approval: the AUTHORITATIVE product data, entered by the Store Admin (prices and stock come from
/// here, never from the cashier or the AI).
class ProductRequestApproval {
  const ProductRequestApproval({
    required this.version,
    required this.name,
    required this.category,
    required this.sellingPrice,
    required this.supplierName,
    this.barcode,
    this.generateBarcode = false,
    this.costPrice,
    this.openingQuantity = 0,
    this.minStock = 0,
    this.useRequestPhoto = false,
  });

  final int version;
  final String name;
  final String? barcode;
  final bool generateBarcode;
  final String category;
  final double sellingPrice;
  final double? costPrice;
  final int openingQuantity;
  final int minStock;
  final String supplierName;
  final bool useRequestPhoto;

  Map<String, dynamic> toJson() => {
    'version': version,
    'name': name,
    if (barcode != null && barcode!.trim().isNotEmpty)
      'barcode': barcode!.trim(),
    'generateBarcode': generateBarcode,
    'category': category,
    'sellingPrice': sellingPrice,
    if (costPrice != null) 'costPrice': costPrice,
    'openingQuantity': openingQuantity,
    'minStock': minStock,
    'supplierName': supplierName,
    'useRequestPhoto': useRequestPhoto,
  };
}

class SubmitOutcome {
  const SubmitOutcome(this.request, {required this.replayed});

  final ProductRequestSummary request;

  /// True when the server already had this request (an earlier attempt did arrive).
  final bool replayed;
}

abstract class ProductRequestApi {
  Future<ProductRequestsAvailability> availability();
  Future<SubmitOutcome> submit(ProductRequestDraft draft, Uint8List? photo);
  Future<ProductRequestPage> mine({
    String? status,
    int page = 0,
    int size = 20,
  });
  Future<ProductRequestPage> store({
    String? status,
    String? query,
    int page = 0,
    int size = 20,
  });
  Future<int> pendingCount();
  Future<ProductRequestDetail> detail(int id);
  Future<Uint8List> image(int id);
  Future<ProductRequestSummary> cancel(int id, int version);
  Future<ProductRequestSummary> reject(int id, int version, String reason);
  Future<ProductRequestSummary> approve(int id, ProductRequestApproval a);
}

class ProductRequestClient implements ProductRequestApi {
  ProductRequestClient(this.http);

  final ApiHttp http;
  static const base = '/product-requests';

  @override
  Future<ProductRequestsAvailability> availability() async {
    try {
      final j = await http.get('$base/status') as Map<String, dynamic>;
      return ProductRequestsAvailability(
        state: j['enabled'] == true ? 'ENABLED' : 'DISABLED',
        canReview: j['canReview'] == true,
        maxImageBytes: (j['maxImageBytes'] as num?)?.toInt() ?? 1572864,
      );
    } on ApiException catch (e) {
      if (e.isNetworkError) {
        return const ProductRequestsAvailability(state: 'OFFLINE');
      }
      // an older store server has no such endpoint (404), or answers with its generic error page
      if (e.isNotFound || e.statusCode == 405) {
        return const ProductRequestsAvailability(state: 'OUTDATED_SERVER');
      }
      return const ProductRequestsAvailability(state: 'ERROR');
    }
  }

  @override
  Future<SubmitOutcome> submit(
    ProductRequestDraft draft,
    Uint8List? photo,
  ) async {
    final j =
        await http.postForm(
              base,
              fields: draft.toFields(),
              fileField: photo == null ? null : 'image',
              bytes: photo,
              timeout: const Duration(seconds: 30),
            )
            as Map<String, dynamic>;
    return SubmitOutcome(
      ProductRequestSummary.fromJson(j['request'] as Map<String, dynamic>),
      replayed: j['replayed'] == true,
    );
  }

  String _q(Map<String, Object?> params) {
    final parts = <String>[
      for (final e in params.entries)
        if (e.value != null && e.value.toString().isNotEmpty)
          '${e.key}=${Uri.encodeQueryComponent(e.value.toString())}',
    ];
    return parts.isEmpty ? '' : '?${parts.join('&')}';
  }

  @override
  Future<ProductRequestPage> mine({
    String? status,
    int page = 0,
    int size = 20,
  }) async => ProductRequestPage.fromJson(
    await http.get(
          '$base/mine${_q({'status': status, 'page': page, 'size': size})}',
        )
        as Map<String, dynamic>,
  );

  @override
  Future<ProductRequestPage> store({
    String? status,
    String? query,
    int page = 0,
    int size = 20,
  }) async => ProductRequestPage.fromJson(
    await http.get(
          '$base${_q({'status': status, 'q': query, 'page': page, 'size': size})}',
        )
        as Map<String, dynamic>,
  );

  @override
  Future<int> pendingCount() async =>
      ((await http.get('$base/pending-count')
                  as Map<String, dynamic>)['pending']
              as num)
          .toInt();

  @override
  Future<ProductRequestDetail> detail(int id) async =>
      ProductRequestDetail.fromJson(
        await http.get('$base/$id') as Map<String, dynamic>,
      );

  @override
  Future<Uint8List> image(int id) async =>
      (await http.getBytes('$base/$id/image')).bytes;

  @override
  Future<ProductRequestSummary> cancel(int id, int version) async =>
      ProductRequestSummary.fromJson(
        await http.post('$base/$id/cancel', {'version': version})
            as Map<String, dynamic>,
      );

  @override
  Future<ProductRequestSummary> reject(
    int id,
    int version,
    String reason,
  ) async => ProductRequestSummary.fromJson(
    await http.post('$base/$id/reject', {'version': version, 'reason': reason})
        as Map<String, dynamic>,
  );

  @override
  Future<ProductRequestSummary> approve(
    int id,
    ProductRequestApproval a,
  ) async => ProductRequestSummary.fromJson(
    await http.post('$base/$id/approve', a.toJson()) as Map<String, dynamic>,
  );
}

List<String> _strings(Object? v) =>
    v is List ? v.whereType<String>().toList() : const [];

List<T> _list<T>(Object? v, T Function(Map<String, dynamic>) f) =>
    v is List ? v.whereType<Map<String, dynamic>>().map(f).toList() : <T>[];
