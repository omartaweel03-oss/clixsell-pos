import '../models/fx.dart';
import '../models/sale.dart';
import '../models/store_info.dart';
import 'api_http.dart';

/// The current invoice as sent to the backend: only product ids and
/// quantities (prices always come from the database).
class SaleDraft {
  const SaleDraft({
    required this.lines,
    this.saleId,
    this.discountType,
    this.discountValue = 0,
    this.paymentMethod,
    this.cashReceivedCents,
    this.cheque,
    this.clientRequestId,
    this.cashCurrency,
    this.cashReceivedForeign,
    this.appliedRateId,
  });

  /// line key → quantity. The key is the product id (pieces), or "productId@packageId" for
  /// a carton / box (quantity = packages).
  final Map<String, int> lines;
  final int? saleId;
  final DiscountType? discountType;
  final double discountValue;
  final PaymentMethod? paymentMethod;

  /// Cash only: what the customer handed over, in cents (agorot). The server
  /// checks it against its own total and answers with the change.
  final int? cashReceivedCents;

  /// CHEQUE only (feature 9): number, bank, amount, dueDate (yyyy-MM-dd), notes.
  final Map<String, dynamic>? cheque;

  /// Offline & Sync M1: one id per checkout, sent again unchanged when the checkout is retried,
  /// so the backend completes it at most once.
  final String? clientRequestId;

  /// V10, cash only: the foreign currency handed over (null = ILS), its exact amount text and the rate shown.
  final String? cashCurrency;
  final String? cashReceivedForeign;
  final int? appliedRateId;

  SaleDraft _copy({int? cashReceivedCents, Map<String, dynamic>? cheque, String? clientRequestId,
      String? cashCurrency, String? cashReceivedForeign, int? appliedRateId}) => SaleDraft(
    lines: lines,
    saleId: saleId,
    discountType: discountType,
    discountValue: discountValue,
    paymentMethod: paymentMethod,
    cashReceivedCents: cashReceivedCents ?? this.cashReceivedCents,
    cheque: cheque ?? this.cheque,
    clientRequestId: clientRequestId ?? this.clientRequestId,
    cashCurrency: cashCurrency ?? this.cashCurrency,
    cashReceivedForeign: cashReceivedForeign ?? this.cashReceivedForeign,
    appliedRateId: appliedRateId ?? this.appliedRateId,
  );

  /// The same draft paid with foreign cash (the whole invoice; change in ILS).
  SaleDraft withForeignCash(String currency, String amount, int appliedRateId) =>
      _copy(cashCurrency: currency, cashReceivedForeign: amount, appliedRateId: appliedRateId);

  /// The same draft with the checkout's request id.
  SaleDraft withClientRequestId(String id) => _copy(clientRequestId: id);

  /// The same draft with the cheque handed over.
  SaleDraft withCheque(Map<String, dynamic> details) => _copy(cheque: details);

  /// The same draft with the cash amount received.
  SaleDraft withCashReceived(int cents) => _copy(cashReceivedCents: cents);

  Map<String, dynamic> toJson() => {
    'saleId': saleId,
    'items': [
      for (final e in lines.entries)
        {
          'productId': int.parse(e.key.split('@').first),
          'quantity': e.value,
          if (e.key.contains('@')) 'packageId': int.parse(e.key.split('@').last),
        },
    ],
    'discountType': discountValue > 0 ? discountType?.apiName : null,
    'discountValue': discountValue > 0 ? discountValue : null,
    'paymentMethod': paymentMethod?.apiName,
    // cents / 100 prints the exact decimal (e.g. 4010 -> 40.1)
    if (cashReceivedCents != null) 'cashReceived': cashReceivedCents! / 100,
    if (cheque != null) 'cheque': cheque,
    if (clientRequestId != null) 'clientRequestId': clientRequestId,
    if (cashCurrency != null) 'cashCurrency': cashCurrency,
    if (cashReceivedForeign != null) 'cashReceivedForeign': cashReceivedForeign,
    if (appliedRateId != null) 'appliedRateId': appliedRateId,
  };
}

/// Cashier Dashboard API (own store only, decided by the backend):
///
/// | Method          | HTTP                                | Database |
/// |-----------------|-------------------------------------|----------|
/// | completeSale    | POST   /api/sales                   | INSERT sale, items, payment, receipt; UPDATE stock |
/// | suspend         | POST / PUT /api/sales/suspended     | INSERT / UPDATE (SUSPENDED) |
/// | listSuspended   | GET    /api/sales/suspended         | SELECT |
/// | getSale         | GET    /api/sales/{id}              | SELECT |
/// | cancelSuspended | DELETE /api/sales/suspended/{id}    | UPDATE status = CANCELED |
/// | lookup          | GET    /api/sales/lookup?code=      | SELECT |
/// | returnProduct   | POST   /api/returns                 | INSERT return; UPDATE stock |
/// | storeSettings   | GET    /api/store                   | SELECT (tax rate, max discount) |
class SalesApiClient {
  SalesApiClient(this._http);

  final ApiHttp _http;

  String get apiBaseUrl => _http.baseUrl;

  /// Sends EXACTLY this checkout body (Offline & Sync M1): a retry repeats the first attempt
  /// byte for byte, request id included, so the backend returns the sale it already completed.
  Future<Sale> completeSaleBody(Map<String, dynamic> body) async => Sale.fromJson(
    await _http.post('/sales', body) as Map<String, dynamic>,
  );

  /// V10: today's foreign cash rates of the store. Never needed for an ILS sale: any failure means "ILS only".
  Future<FxRates> fxRates() async {
    try {
      return FxRates.fromJson(await _http.get('/fx/rates') as Map<String, dynamic>);
    } catch (_) {
      return FxRates.none;
    }
  }

  Future<Sale> completeSale(SaleDraft draft) async => Sale.fromJson(
    await _http.post('/sales', draft.toJson()) as Map<String, dynamic>,
  );

  /// Suspends a new invoice, or suspends a resumed one again (keeps its number).
  Future<Sale> suspend(SaleDraft draft) async {
    final body = draft.toJson();
    final json = draft.saleId == null
        ? await _http.post('/sales/suspended', body)
        : await _http.put('/sales/suspended/${draft.saleId}', body);
    return Sale.fromJson(json as Map<String, dynamic>);
  }

  Future<List<Sale>> listSuspended() async =>
      (await _http.get('/sales/suspended') as List<dynamic>)
          .map((e) => Sale.fromJson(e as Map<String, dynamic>))
          .toList();

  /// A6: the full address of the customer's read-only receipt page for this completed sale
  /// (GET /api/sales/{id}/receipt-link answers only its path; the page is served by the same server).
  Future<String> receiptPageUrl(int saleId) async {
    final body =
        await _http.get('/sales/$saleId/receipt-link') as Map<String, dynamic>;
    final base = _http.baseUrl.replaceFirst(RegExp(r'/api/?$'), '');
    return '$base${body['path']}';
  }

  Future<Sale> getSale(int saleId) async =>
      Sale.fromJson(await _http.get('/sales/$saleId') as Map<String, dynamic>);

  Future<Sale> cancelSuspended(int saleId) async => Sale.fromJson(
    await _http.delete('/sales/suspended/$saleId') as Map<String, dynamic>,
  );

  /// A completed sale by invoice number (e.g. INV-000012) or receipt QR code.
  Future<Sale> lookup(String code) async => Sale.fromJson(
    await _http.get(
          '/sales/lookup?code=${Uri.encodeQueryComponent(code.trim())}',
        )
        as Map<String, dynamic>,
  );

  Future<ReturnResult> returnProduct({
    required int saleId,
    required int saleItemId,
    required int quantity,
    required String reason,
    String? requestKey,
  }) async => ReturnResult.fromJson(
    await _http.post('/returns', {
          'saleId': saleId,
          'saleItemId': saleItemId,
          'quantity': quantity,
          'reason': reason.trim(),
          'requestKey': ?requestKey,
        })
        as Map<String, dynamic>,
  );

  /// The user's own store, including its tax rate and maximum discount.
  Future<StoreInfo> storeSettings() async =>
      StoreInfo.fromJson(await _http.get('/store') as Map<String, dynamic>);
}
