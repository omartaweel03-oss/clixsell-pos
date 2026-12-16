/// GET /api/system/update-status: the automatic update exactly as the store server knows it.
///
/// Honest by design: [updater] is null until the ClixSellUpdater service on the store server computer has really
/// reported something (an older updater never does); the app never derives progress or success on its own.
class UpdateStatus {
  const UpdateStatus({
    this.running,
    this.installation,
    this.updater,
    this.checkRequestedAt,
    this.postponedUntil,
    this.postponedBy,
  });

  factory UpdateStatus.fromJson(Map<String, dynamic> json) {
    final req = (json['requests'] as Map<String, dynamic>?) ?? const {};
    final run = json['running'] as Map<String, dynamic>?;
    final inst = json['installation'] as Map<String, dynamic>?;
    final upd = json['updater'] as Map<String, dynamic>?;
    return UpdateStatus(
      running: run == null ? null : ReleaseInfo.fromJson(run),
      installation: inst == null ? null : InstallationInfo.fromJson(inst),
      updater: upd == null ? null : UpdaterReport.fromJson(upd),
      checkRequestedAt: DateTime.tryParse('${req['checkRequestedAt'] ?? ''}'),
      postponedUntil: DateTime.tryParse('${req['postponedUntil'] ?? ''}'),
      postponedBy: req['postponedBy'] as String?,
    );
  }

  /// The release this store server runs (null when run from sources).
  final ReleaseInfo? running;

  /// What setup / the updater recorded on this computer (null when not installed by setup).
  final InstallationInfo? installation;

  /// The last real report of the updater service (null = it has not reported).
  final UpdaterReport? updater;
  final DateTime? checkRequestedAt;
  final DateTime? postponedUntil;
  final String? postponedBy;
}

class ReleaseInfo {
  const ReleaseInfo({
    this.version,
    this.build,
    this.sourceCommit,
    this.schema,
    this.versionDir,
  });

  factory ReleaseInfo.fromJson(Map<String, dynamic> j) => ReleaseInfo(
    version: j['version'] as String?,
    build: (j['build'] as num?)?.toInt(),
    sourceCommit: j['sourceCommit'] as String?,
    schema: j['schema'] as String?,
    versionDir: j['versionDir'] as String?,
  );

  final String? version;
  final int? build;
  final String? sourceCommit;
  final String? schema;
  final String? versionDir;

  String get shortCommit {
    final c = sourceCommit;
    return c == null || c.length < 7 ? (c ?? '') : c.substring(0, 7);
  }
}

class InstallationInfo {
  const InstallationInfo({
    this.mode,
    this.previousVersionDir,
    this.updatedAt,
    this.updatedBy,
    this.serverHold = false,
  });

  factory InstallationInfo.fromJson(Map<String, dynamic> j) => InstallationInfo(
    mode: j['mode'] as String?,
    previousVersionDir: j['previousVersionDir'] as String?,
    updatedAt: DateTime.tryParse('${j['updatedAt'] ?? ''}'),
    updatedBy: j['updatedBy'] as String?,
    serverHold: j['serverHold'] == true,
  );

  final String? mode;
  final String? previousVersionDir;
  final DateTime? updatedAt;
  final String? updatedBy;
  final bool serverHold;

  /// True when the last change of this installation was made by the automatic updater.
  bool get updatedAutomatically => updatedBy == 'clixsell-updater';
}

/// The updater's states (exactly the server's list; anything else is shown as unknown).
enum UpdaterState {
  idle,
  disabled,
  checking,
  upToDate,
  available,
  downloading,
  verifying,
  waitingForSafeTime,
  postponed,
  installing,
  installed,
  rolledBack,
  aborted,
  rejected,
  needsAttention,
  busy,
  error,
  repaired,
  resolved,
  unknown;

  static UpdaterState parse(String? s) => switch (s) {
    'IDLE' => idle,
    'DISABLED' => disabled,
    'CHECKING' => checking,
    'UP_TO_DATE' => upToDate,
    'AVAILABLE' => available,
    'DOWNLOADING' => downloading,
    'VERIFYING' => verifying,
    'WAITING_FOR_SAFE_TIME' => waitingForSafeTime,
    'POSTPONED' => postponed,
    'INSTALLING' => installing,
    'INSTALLED' => installed,
    'ROLLED_BACK' => rolledBack,
    'ABORTED' => aborted,
    'REJECTED' => rejected,
    'NEEDS_ATTENTION' => needsAttention,
    'BUSY' => busy,
    'ERROR' => error,
    'REPAIRED' => repaired,
    'RESOLVED' => resolved,
    _ => unknown,
  };

  /// A state in which an update is actively being processed (the panel refreshes faster).
  bool get active =>
      this == checking ||
      this == available ||
      this == downloading ||
      this == verifying ||
      this == installing;
}

class UpdaterReport {
  const UpdaterReport({
    required this.state,
    this.detail,
    this.fromVersionDir,
    this.toVersion,
    this.toBuild,
    this.toVersionDir,
    this.downloadedBytes,
    this.totalBytes,
    this.nextCheckAt,
    this.environment,
    this.enabled,
    this.receivedAt,
    this.ageSeconds = 0,
    this.live = false,
  });

  factory UpdaterReport.fromJson(Map<String, dynamic> j) => UpdaterReport(
    state: UpdaterState.parse(j['state'] as String?),
    detail: j['detail'] as String?,
    fromVersionDir: j['fromVersionDir'] as String?,
    toVersion: j['toVersion'] as String?,
    toBuild: (j['toBuild'] as num?)?.toInt(),
    toVersionDir: j['toVersionDir'] as String?,
    downloadedBytes: (j['downloadedBytes'] as num?)?.toInt(),
    totalBytes: (j['totalBytes'] as num?)?.toInt(),
    nextCheckAt: DateTime.tryParse('${j['nextCheckAt'] ?? ''}'),
    environment: j['environment'] as String?,
    enabled: j['enabled'] as bool?,
    receivedAt: DateTime.tryParse('${j['receivedAt'] ?? ''}'),
    ageSeconds: (j['ageSeconds'] as num?)?.toInt() ?? 0,
    live: j['live'] == true,
  );

  final UpdaterState state;
  final String? detail;
  final String? fromVersionDir;
  final String? toVersion;
  final int? toBuild;
  final String? toVersionDir;
  final int? downloadedBytes;
  final int? totalBytes;
  final DateTime? nextCheckAt;
  final String? environment;
  final bool? enabled;
  final DateTime? receivedAt;
  final int ageSeconds;
  final bool live;

  /// The REAL download fraction (bytes written / signed size), or null when unknown.
  double? get fraction {
    final d = downloadedBytes, t = totalBytes;
    if (d == null || t == null || t <= 0) return null;
    return (d / t).clamp(0.0, 1.0);
  }
}
