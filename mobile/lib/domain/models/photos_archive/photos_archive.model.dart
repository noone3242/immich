enum ArchiveClassification {
  photo,
  livePhoto,
  video,
  notFound,
  hidden,
  noFullAccess,
  editedOriginalNotArchived,
  unsupportedResourceSet,
  sharedOrNotInLibrary;

  bool get isArchivable => this == photo || this == livePhoto || this == video;
}

enum ArchiveBlockReason {
  notUploaded,
  notFound,
  hidden,
  noFullAccess,
  editedOriginalNotArchived,
  unsupportedResourceSet,
  iCloudOnlyNotAllowed,
  remoteNotEligible,
  remoteMismatch,
  livePhotoMotionMissing,
  snapshotNotSynced,
  albumRemoteMissing,
  albumNotConfirmed,
  photosChanged,
  verifyFailed,
  proofExpired,
  scopeChanged,
  networkError,
  remoteRejected,
  sharedOrNotInLibrary,
  favoriteNotSynced,
  cleanupRunning,
}

enum ArchiveDeletionState { none, deleted, unknown }

enum ArchiveAlbumState { active, localDeleted, remoteMissing }

enum ArchiveDeleteVerdict { deleted, none, unknown }

class ArchiveScope {
  final String profileId;
  final String userId;
  final String deviceId;
  final String sourceScopeId;
  final int generation;
  final String endpoint;
  final Set<String> endpointAliases;

  const ArchiveScope({
    required this.profileId,
    required this.userId,
    required this.deviceId,
    required this.sourceScopeId,
    required this.generation,
    required this.endpoint,
    required this.endpointAliases,
  });
}

class ArchiveServerProfile {
  final String profileId;
  final String loginUrl;
  final String userId;
  final Set<String> endpointAliases;
  final bool active;

  const ArchiveServerProfile({
    required this.profileId,
    required this.loginUrl,
    required this.userId,
    required this.endpointAliases,
    required this.active,
  });
}

class ArchiveAssetRecord {
  final String sourceScopeId;
  final String localId;
  final String serverProfileId;
  final String sourceAssetKey;
  final String? remoteId;
  final String? motionRemoteId;
  final ArchiveClassification? classification;
  final String? manifestFingerprint;
  final String? photosSnapshotFingerprint;
  final int provisionalRevision;
  final String? provisionalContentHash;
  final String? provisionalSyncedHash;
  final bool photosFavoriteLastSeen;
  final bool archiveSelected;
  final DateTime? archiveSelectedAt;
  final DateTime? lastL3At;
  final String? lastL3Result;
  final ArchiveBlockReason? blockReason;
  final String? lastError;
  final int attempts;
  final DateTime? nextAttemptAt;
  final ArchiveDeletionState deletionState;
  final DateTime? localDeletedAt;

  const ArchiveAssetRecord({
    required this.sourceScopeId,
    required this.localId,
    required this.serverProfileId,
    required this.sourceAssetKey,
    this.remoteId,
    this.motionRemoteId,
    this.classification,
    this.manifestFingerprint,
    this.photosSnapshotFingerprint,
    this.provisionalRevision = 0,
    this.provisionalContentHash,
    this.provisionalSyncedHash,
    this.photosFavoriteLastSeen = false,
    this.archiveSelected = false,
    this.archiveSelectedAt,
    this.lastL3At,
    this.lastL3Result,
    this.blockReason,
    this.lastError,
    this.attempts = 0,
    this.nextAttemptAt,
    this.deletionState = ArchiveDeletionState.none,
    this.localDeletedAt,
  });

  bool get provisionalSynced => provisionalContentHash != null && provisionalContentHash == provisionalSyncedHash;
}

class ArchiveAlbumRecord {
  final String sourceScopeId;
  final String albumLocalId;
  final String serverProfileId;
  final bool selected;
  final String? remoteAlbumId;
  final String lastLocalName;
  final String? lastPushedName;
  final ArchiveAlbumState state;

  const ArchiveAlbumRecord({
    required this.sourceScopeId,
    required this.albumLocalId,
    required this.serverProfileId,
    required this.selected,
    this.remoteAlbumId,
    required this.lastLocalName,
    this.lastPushedName,
    this.state = ArchiveAlbumState.active,
  });

  ArchiveAlbumRecord copyWith({
    bool? selected,
    String? remoteAlbumId,
    String? lastLocalName,
    String? lastPushedName,
    ArchiveAlbumState? state,
  }) => ArchiveAlbumRecord(
    sourceScopeId: sourceScopeId,
    albumLocalId: albumLocalId,
    serverProfileId: serverProfileId,
    selected: selected ?? this.selected,
    remoteAlbumId: remoteAlbumId ?? this.remoteAlbumId,
    lastLocalName: lastLocalName ?? this.lastLocalName,
    lastPushedName: lastPushedName ?? this.lastPushedName,
    state: state ?? this.state,
  );
}

class ArchiveRemoteAsset {
  final String id;
  final String checksum;
  final String ownerId;
  final bool isTrashed;
  final bool isOffline;
  final bool isLocked;
  final bool isFavorite;
  final String? livePhotoVideoId;

  const ArchiveRemoteAsset({
    required this.id,
    required this.checksum,
    required this.ownerId,
    required this.isTrashed,
    required this.isOffline,
    required this.isLocked,
    required this.isFavorite,
    this.livePhotoVideoId,
  });

  bool isEligibleFor(String userId) => ownerId == userId && !isTrashed && !isOffline && !isLocked;
}

class ArchiveRemoteAlbum {
  final String id;
  final String name;
  final String ownerId;

  const ArchiveRemoteAlbum({required this.id, required this.name, required this.ownerId});
}

enum ArchiveAlbumAddStatus { added, duplicate, failed }

class ArchiveDigest {
  final String sha1;
  final int byteCount;

  const ArchiveDigest({required this.sha1, required this.byteCount});

  @override
  bool operator ==(Object other) => other is ArchiveDigest && other.sha1 == sha1 && other.byteCount == byteCount;

  @override
  int get hashCode => Object.hash(sha1, byteCount);

  @override
  String toString() => 'ArchiveDigest($sha1, $byteCount)';
}

class ArchiveScopeChangedException implements Exception {
  final String reason;

  const ArchiveScopeChangedException(this.reason);

  @override
  String toString() => 'ArchiveScopeChangedException($reason)';
}

class ArchiveRemoteReadException implements Exception {
  final String reason;
  final bool retryable;

  const ArchiveRemoteReadException(this.reason, {this.retryable = false});

  @override
  String toString() => 'ArchiveRemoteReadException($reason)';
}

class ArchiveApiException implements Exception {
  final int? statusCode;
  final String message;

  const ArchiveApiException(this.message, {this.statusCode});

  bool get isRetryable => statusCode == null || statusCode! >= 500 || statusCode == 429;

  @override
  String toString() => 'ArchiveApiException($statusCode, $message)';
}
