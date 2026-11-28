import 'dart:async';

import 'package:flutter/widgets.dart';

import '../services/health_api_client.dart';

/// Whether the LOCAL store backend answers (Offline & Sync M1). Not the internet, not a cloud.
enum BackendStatus { unknown, connected, disconnected }

/// Asks GET /api/health now and then; requests that fail on the network also report here.
class ConnectionMonitor extends ChangeNotifier {
  ConnectionMonitor(this._api, {this.interval = const Duration(seconds: 10)});

  final HealthApiClient _api;
  final Duration interval;
  Timer? _timer;
  bool _checking = false;
  bool _disposed = false;

  BackendStatus _status = BackendStatus.unknown;
  BackendStatus get status => _status;

  void start() {
    check();
    _timer ??= Timer.periodic(interval, (_) => check());
  }

  Future<void> check() async {
    if (_checking || _disposed) return;
    _checking = true;
    try {
      final up = await _api.isUp();
      _set(up ? BackendStatus.connected : BackendStatus.disconnected);
    } finally {
      _checking = false;
    }
  }

  /// A request just failed on the network / just succeeded.
  void reportUnreachable() => _set(BackendStatus.disconnected);
  void reportReachable() => _set(BackendStatus.connected);

  void _set(BackendStatus s) {
    if (_disposed || s == _status) return;
    _status = s;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}
