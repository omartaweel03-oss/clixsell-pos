/// GET /api/sync/status (Offline & Sync Phase 2): the store server's outbox, as the signed-in administrator may
/// see it (a Store Admin: own store's events; the System Admin: the whole installation).
class SyncStatus {
  const SyncStatus({
    required this.configured,
    required this.synced,
    required this.pending,
    required this.sent,
    required this.acked,
    required this.quarantined,
    this.lastSuccessAt,
    this.lastAttemptAt,
    this.lastErrorCode,
    this.consecutiveFailures = 0,
    this.blockedOutboxId,
    this.blockedOwnStore = false,
  });

  factory SyncStatus.fromJson(Map<String, dynamic> json) {
    final events = (json['events'] as Map<String, dynamic>?) ?? const {};
    int n(String k) => (events[k] as num?)?.toInt() ?? 0;
    final blocked = json['blockedAt'] as Map<String, dynamic>?;
    return SyncStatus(
      configured: json['configured'] == true,
      synced: json['synced'] == true,
      pending: n('pending'),
      sent: n('sent'),
      acked: n('acked'),
      quarantined: n('quarantined'),
      lastSuccessAt: json['lastSuccessAt'] as String?,
      lastAttemptAt: json['lastAttemptAt'] as String?,
      lastErrorCode: json['lastErrorCode'] as String?,
      consecutiveFailures: (json['consecutiveFailures'] as num?)?.toInt() ?? 0,
      blockedOutboxId: (blocked?['outboxId'] as num?)?.toInt(),
      blockedOwnStore: blocked?['ownStore'] == true,
    );
  }

  final bool configured;

  /// Only true when central synchronization is configured AND nothing is unresolved (the server decides).
  final bool synced;
  final int pending;
  final int sent;
  final int acked;
  final int quarantined;
  final String? lastSuccessAt;
  final String? lastAttemptAt;
  final String? lastErrorCode;
  final int consecutiveFailures;

  /// The event the central server stopped at (the stream never skips it).
  final int? blockedOutboxId;
  final bool blockedOwnStore;

  /// Events not yet confirmed by the central server.
  int get waiting => pending + sent;

  SyncState get state {
    if (quarantined > 0) return SyncState.quarantined;
    if (blockedOutboxId != null) return SyncState.blocked;
    if (!configured) return SyncState.notConfigured;
    if (synced) return SyncState.synced;
    if (lastErrorCode != null) return SyncState.error;
    return SyncState.pending;
  }
}

enum SyncState { notConfigured, synced, pending, error, blocked, quarantined }
