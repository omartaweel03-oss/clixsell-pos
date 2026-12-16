import '../models/update_status.dart';
import 'api_http.dart';

/// Settings → Software updates → backend (System Admin, Store Admin).
///
/// | Method   | Request                                   |
/// |----------|-------------------------------------------|
/// | status   | GET  /api/system/update-status            |
/// | checkNow | POST /api/system/update-status/check      |
/// | postpone | POST /api/system/update-status/postpone   |
/// | resume   | POST /api/system/update-status/resume     |
///
/// It can only ASK the updater to check now or to wait; update sources, trust and signing keys can never be changed
/// from the app, and "check now" never skips a safety check on the server computer.
class UpdateApiClient {
  UpdateApiClient(this._http);

  final ApiHttp _http;

  Future<UpdateStatus> status() async => UpdateStatus.fromJson(
    await _http.get('/system/update-status') as Map<String, dynamic>,
  );

  Future<void> checkNow() async {
    await _http.post('/system/update-status/check');
  }

  Future<void> postpone(int hours) async {
    await _http.post('/system/update-status/postpone', {'hours': hours});
  }

  Future<void> resume() async {
    await _http.post('/system/update-status/resume');
  }
}
