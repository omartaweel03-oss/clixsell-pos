import '../models/fx.dart';
import 'api_http.dart';

/// Foreign cash rates and policies → backend (/api/fx/**, /api/reports/fx). Cashiers may only read today's rates.
/// Nothing here is needed for an ILS sale: if it fails, the POS simply offers ILS only.
class FxApiClient {
  FxApiClient(this._http);

  final ApiHttp _http;

  Future<FxRates> rates() async => FxRates.fromJson(await _http.get('/fx/rates') as Map<String, dynamic>);

  Future<List<FxPolicy>> policies() async => [
    for (final p in await _http.get('/fx/policies') as List<dynamic>) FxPolicy.fromJson(p as Map<String, dynamic>),
  ];

  Future<FxPolicy> updatePolicy(String currency, Map<String, dynamic> body) async =>
      FxPolicy.fromJson(await _http.put('/fx/policies/$currency', body) as Map<String, dynamic>);

  Future<Map<String, dynamic>> settings() async => await _http.get('/fx/settings') as Map<String, dynamic>;

  Future<Map<String, dynamic>> updateSettings({required int ilsChangeUnitMinor, String? timezone}) async =>
      await _http.put('/fx/settings', {'ilsChangeUnitMinor': ilsChangeUnitMinor, 'businessTimezone': ?timezone})
          as Map<String, dynamic>;

  /// [rate] is the exact decimal text ("3.20"); [confirmDeviation] after RATE_DEVIATION_CONFIRM.
  Future<FxRate> manualRate(String currency, String rate, String reason, {bool confirmDeviation = false}) async =>
      FxRate.fromJson(
        await _http.post('/fx/rates/manual', {
              'currency': currency,
              'rate': rate,
              'reason': reason,
              if (confirmDeviation) 'confirmDeviation': true,
            })
            as Map<String, dynamic>,
      );

  Future<void> withdraw(int appliedRateId, String reason) async =>
      _http.post('/fx/rates/$appliedRateId/withdraw', {'reason': reason});

  Future<Map<String, dynamic>> history({int limit = 50}) async =>
      await _http.get('/fx/history?limit=$limit') as Map<String, dynamic>;

  Future<Map<String, dynamic>> report(String from, String to) async =>
      await _http.get('/reports/fx?from=$from&to=$to') as Map<String, dynamic>;
}
