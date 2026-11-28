import 'api_http.dart';

/// GET /api/health (Offline & Sync M1): does the LOCAL store backend — and its database — answer?
/// It says nothing about the internet: ClixSell does not use a cloud yet.
class HealthApiClient {
  HealthApiClient(this._http);

  final ApiHttp _http;

  /// True when the backend answered {"status":"UP"}; false for any error, timeout or DOWN.
  Future<bool> isUp() async {
    try {
      final body = await _http.get('/health');
      return body is Map && body['status'] == 'UP';
    } on ApiException {
      return false;
    }
  }
}
