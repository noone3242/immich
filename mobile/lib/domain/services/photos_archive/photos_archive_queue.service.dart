import 'dart:async';

import 'package:collection/collection.dart';
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_coordinator.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_scope.service.dart';
import 'package:immich_mobile/domain/utils/photos_archive.utils.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/photos_archive.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/photos_archive_api.repository.dart';
import 'package:immich_mobile/platform/photos_archive_api.g.dart';
import 'package:logging/logging.dart';

typedef ArchiveMotionUploader = Future<String?> Function(ArchiveScope scope, ArchiveTaskGuard guard, String localId);

const kArchiveRetryBackoff = [Duration(minutes: 1), Duration(minutes: 5), Duration(minutes: 30), Duration(hours: 2)];
const kArchiveMaxAttempts = 15;
const _kManifestChunk = 100;

class ArchiveReconcileResult {
  final bool ran;
  final int processed;
  final int synced;
  final int blocked;
  final String? skippedReason;

  const ArchiveReconcileResult({
    required this.ran,
    this.processed = 0,
    this.synced = 0,
    this.blocked = 0,
    this.skippedReason,
  });
}

class _AssetWork {
  final ArchiveUploadedAsset uploaded;
  final PlatformResourceManifest manifest;
  final ArchiveResourcePlan plan;
  final ArchiveAssetRecord previous;
  bool archiveSelected;
  DateTime? archiveSelectedAt;
  String? motionRemoteId;
  bool favoriteEdgeApplied = false;
  ArchiveBlockReason? blockReason;
  String? lastError;

  _AssetWork({
    required this.uploaded,
    required this.manifest,
    required this.plan,
    required this.previous,
    required this.archiveSelected,
    required this.archiveSelectedAt,
    this.blockReason,
  });
}

class PhotosArchiveQueueService {
  final PhotosArchiveScopeService _scopeService;
  final PhotosArchiveRepository _repository;
  final PhotosArchiveApi _nativeApi;
  final ArchiveApiFactory _apiFactory;
  final ArchiveMotionUploader _motionUploader;
  final bool Function() _isForeground;
  final Future<bool> Function() _serverSupportsArchive;
  final String _appVersion;
  final DateTime Function() _now;
  final PhotosArchiveCoordinator _coordinator;
  final Logger _log = Logger('PhotosArchiveQueueService');

  ArchiveTaskGuard? _running;
  Completer<void>? _cancellation;

  PhotosArchiveQueueService({
    required this._coordinator,
    required this._scopeService,
    required this._repository,
    required this._nativeApi,
    required this._apiFactory,
    required this._motionUploader,
    required this._isForeground,
    required this._serverSupportsArchive,
    required this._appVersion,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now {
    _coordinator.registerReconcile(() async {
      await reconcile();
    });
  }

  bool get isRunning => _running != null;

  void pause() {
    final cancellation = _cancellation;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
  }

  Future<ArchiveReconcileResult> reconcile() async {
    if (!_scopeService.isEnabled) {
      return const ArchiveReconcileResult(ran: false, skippedReason: 'disabled');
    }
    if (!_isForeground()) {
      return const ArchiveReconcileResult(ran: false, skippedReason: 'background');
    }
    final result = await _coordinator.runReconcile(_reconcileExclusively, stop: pause);
    return result ??
        ArchiveReconcileResult(
          ran: false,
          skippedReason: _coordinator.isCleanupActive ? 'cleanup running' : 'already running',
        );
  }

  Future<ArchiveReconcileResult> _reconcileExclusively() async {
    final cancellation = _cancellation = Completer<void>();
    if (!await _serverSupportsArchive()) {
      return const ArchiveReconcileResult(ran: false, skippedReason: 'server unsupported');
    }

    final authorization = await _nativeApi.getAuthorizationStatus();
    final scope = await _scopeService.resolve(authorization: authorization);
    if (scope == null) {
      return const ArchiveReconcileResult(ran: false, skippedReason: 'not logged in');
    }

    final guard = ArchiveTaskGuard(scope, cancellation: cancellation);
    _running = guard;
    try {
      guard.check();
      return await _reconcile(scope, guard, authorization);
    } on ArchiveScopeChangedException catch (error) {
      _log.info('Archive reconcile stopped: ${error.reason}');
      return ArchiveReconcileResult(ran: false, skippedReason: error.reason);
    } finally {
      if (identical(_running, guard)) {
        _running = null;
      }
    }
  }

  Future<ArchiveReconcileResult> _reconcile(ArchiveScope scope, ArchiveTaskGuard guard, String authorization) async {
    if (await _libraryWasReplaced(scope)) {
      await _scopeService.resetLibraryEpoch();
      throw const ArchiveScopeChangedException('photos library epoch reset');
    }

    final api = await _apiFactory(scope);
    final albumMap = await _syncAlbumMappings(scope, guard, api);
    final missingAlbums = albumMap.missing;
    final uploaded = await _repository.getUploadedAssets(scope.userId);
    final syncFavorites = Store.get(StoreKey.photosArchiveSyncFavorites, true);

    var processed = 0;
    var synced = 0;
    var blocked = 0;
    for (final chunk in uploaded.slices(_kManifestChunk)) {
      guard.check();
      final due = <ArchiveUploadedAsset>[];
      final previousById = <String, ArchiveAssetRecord>{};
      for (final asset in chunk) {
        final previous =
            await _repository.getAsset(scope.sourceScopeId, asset.localId) ??
            ArchiveAssetRecord(
              sourceScopeId: scope.sourceScopeId,
              localId: asset.localId,
              serverProfileId: scope.profileId,
              sourceAssetKey: archiveSourceAssetKey(scope.sourceScopeId, asset.localId),
            );
        final nextAttempt = previous.nextAttemptAt;
        if (nextAttempt != null && nextAttempt.isAfter(_now())) {
          continue;
        }
        previousById[asset.localId] = previous;
        due.add(asset);
      }
      if (due.isEmpty) {
        continue;
      }

      final manifests = {
        for (final manifest in await _nativeApi.getResourceManifests(due.map((a) => a.localId).toList()))
          manifest.assetId: manifest,
      };

      final works = <_AssetWork>[];
      for (final asset in due) {
        final manifest = manifests[asset.localId];
        if (manifest == null) {
          continue;
        }
        final plan = classifyArchiveManifest(manifest, forCleanup: false);
        final previous = previousById[asset.localId]!;
        works.add(
          _AssetWork(
            uploaded: asset,
            manifest: manifest,
            plan: plan,
            previous: previous,
            archiveSelected: previous.archiveSelected,
            archiveSelectedAt: previous.archiveSelectedAt,
            blockReason: archiveBlockReasonFor(plan.classification),
          ),
        );
      }

      for (final work in works) {
        await _runStep(work, () async {
          if (syncFavorites) {
            await _applyFavoriteEdge(guard, api, work);
          }
          if (work.plan.isLivePhoto) {
            work.motionRemoteId = await _ensureMotion(scope, guard, api, work);
            if (work.motionRemoteId == null) {
              work.blockReason ??= ArchiveBlockReason.livePhotoMotionMissing;
            }
          }
        });
      }

      await _addAlbumMemberships(guard, api, works, albumMap.active, missingAlbums);

      for (final work in works) {
        processed++;
        final record = await _writeProvisionalSnapshot(scope, guard, api, work, albumMap.active);
        if (record.provisionalSynced) {
          synced++;
        }
        if (record.blockReason != null) {
          blocked++;
        }
      }
    }

    await _markRemovedFromPhotos(scope, guard, api, uploaded.map((asset) => asset.localId).toSet(), authorization);

    return ArchiveReconcileResult(ran: true, processed: processed, synced: synced, blocked: blocked);
  }

  Future<void> _markRemovedFromPhotos(
    ArchiveScope scope,
    ArchiveTaskGuard guard,
    PhotosArchiveApiRepository api,
    Set<String> stillUploaded,
    String authorization,
  ) async {
    if (authorization != kArchiveAuthorized) {
      return;
    }
    final tracked = (await _repository.getAssetsForScope(scope.sourceScopeId))
        .where(
          (record) =>
              record.remoteId != null &&
              record.deletionState != ArchiveDeletionState.deleted &&
              !stillUploaded.contains(record.localId),
        )
        .toList();
    for (final chunk in tracked.slices(_kManifestChunk)) {
      guard.check();
      final manifests = await _nativeApi.getResourceManifests(chunk.map((record) => record.localId).toList());
      final missing = {
        for (final manifest in manifests)
          if (!manifest.found && manifest.authorization == kArchiveAuthorized) manifest.assetId,
      };
      for (final record in chunk.where((record) => missing.contains(record.localId))) {
        final removedAt = _now();
        try {
          await _recordRemovalOnServer(guard, api, record, removedAt);
        } on ArchiveApiException catch (error) {
          _log.warning('Could not record the Photos removal of ${record.localId}', error);
        }
        await _repository.transaction(() async {
          guard.check();
          await _repository.upsertAsset(
            ArchiveAssetRecord(
              sourceScopeId: record.sourceScopeId,
              localId: record.localId,
              serverProfileId: record.serverProfileId,
              sourceAssetKey: record.sourceAssetKey,
              remoteId: record.remoteId,
              motionRemoteId: record.motionRemoteId,
              classification: record.classification,
              manifestFingerprint: record.manifestFingerprint,
              photosSnapshotFingerprint: record.photosSnapshotFingerprint,
              provisionalRevision: record.provisionalRevision,
              provisionalContentHash: record.provisionalContentHash,
              provisionalSyncedHash: record.provisionalSyncedHash,
              photosFavoriteLastSeen: record.photosFavoriteLastSeen,
              archiveSelected: record.archiveSelected,
              archiveSelectedAt: record.archiveSelectedAt,
              lastL3At: record.lastL3At,
              lastL3Result: record.lastL3Result,
              blockReason: ArchiveBlockReason.notFound,
              lastError: record.lastError,
              deletionState: ArchiveDeletionState.deleted,
              localDeletedAt: record.localDeletedAt ?? removedAt,
            ),
          );
        });
      }
    }
  }

  Future<void> _recordRemovalOnServer(
    ArchiveTaskGuard guard,
    PhotosArchiveApiRepository api,
    ArchiveAssetRecord record,
    DateTime removedAt,
  ) async {
    final remoteId = record.remoteId!;
    final key = archiveMetadataKey(record.sourceAssetKey);
    final existing = await api.getMetadata(remoteId, key);
    if (existing == null || existing.containsKey('removedFromPhotosAt')) {
      return;
    }
    final revision = existing['revision'];
    final document = {
      ...existing,
      'removedFromPhotosAt': removedAt.toUtc().toIso8601String(),
      'revision': (revision is int ? revision : record.provisionalRevision) + 1,
    };
    guard.check();
    await api.putMetadata(remoteId, key, document);
    guard.check();
  }

  Future<void> _runStep(_AssetWork work, Future<void> Function() step) async {
    try {
      await step();
    } on ArchiveApiException catch (error) {
      work.lastError = error.toString();
      work.blockReason = error.isRetryable ? ArchiveBlockReason.networkError : ArchiveBlockReason.remoteRejected;
    }
  }

  Future<bool> _libraryWasReplaced(ArchiveScope scope) async {
    final sealed = (await _repository.getAssetsForScope(
      scope.sourceScopeId,
    )).where((record) => record.lastL3Result == 'sealed' && record.deletionState == ArchiveDeletionState.none).toList();
    if (sealed.isEmpty) {
      return false;
    }
    final manifests = await _nativeApi.getResourceManifests(sealed.map((r) => r.localId).toList());
    return manifests.isNotEmpty && manifests.every((m) => !m.found && m.authorization == kArchiveAuthorized);
  }

  Future<void> _applyFavoriteEdge(ArchiveTaskGuard guard, PhotosArchiveApiRepository api, _AssetWork work) async {
    if (!work.manifest.found || !work.manifest.isFavorite || work.previous.photosFavoriteLastSeen) {
      return;
    }
    guard.check();
    await api.setFavorite(work.uploaded.remoteId);
    guard.check();
    work.favoriteEdgeApplied = true;
    work.archiveSelected = true;
    work.archiveSelectedAt ??= _now();
  }

  Future<String?> _ensureMotion(
    ArchiveScope scope,
    ArchiveTaskGuard guard,
    PhotosArchiveApiRepository api,
    _AssetWork work,
  ) async {
    final stillId = work.uploaded.remoteId;
    final still = await api.getAsset(stillId);
    if (still == null || !still.isEligibleFor(scope.userId)) {
      work.blockReason ??= ArchiveBlockReason.remoteNotEligible;
      return null;
    }
    final knownMotionId = work.previous.motionRemoteId;
    final sourceUnchanged =
        work.previous.remoteId == stillId &&
        work.previous.manifestFingerprint == archiveManifestFingerprint(work.manifest);
    if (sourceUnchanged && knownMotionId != null && still.livePhotoVideoId == knownMotionId) {
      final video = await api.getAsset(knownMotionId);
      if (video != null && video.isEligibleFor(scope.userId)) {
        return knownMotionId;
      }
    }
    final localHash = await _nativeApi.hashResource(
      work.uploaded.localId,
      work.plan.pairedVideoKind!,
      Store.get(StoreKey.photosArchiveAllowICloudDownload, false),
    );
    final expected = localHash.sha1;
    if (expected == null) {
      work.lastError = localHash.errorCode ?? localHash.error;
      return null;
    }

    final currentVideoId = still.livePhotoVideoId;
    if (currentVideoId != null && await _isQualifiedMotion(scope, api, currentVideoId, expected)) {
      return currentVideoId;
    }

    String? targetId;
    final candidate = await _repository.findOwnedRemoteIdByChecksum(scope.userId, expected);
    if (candidate != null && await _isQualifiedMotion(scope, api, candidate, expected)) {
      targetId = candidate;
    }
    if (targetId == null) {
      guard.check();
      final uploadedId = await _motionUploader(scope, guard, work.uploaded.localId);
      guard.check();
      if (uploadedId != null && await _isQualifiedMotion(scope, api, uploadedId, expected)) {
        targetId = uploadedId;
      }
    }
    if (targetId == null) {
      return null;
    }

    if (currentVideoId != targetId) {
      guard.check();
      await api.setLivePhotoVideoId(stillId, targetId);
      guard.check();
    }
    final stillAfter = await api.getAsset(stillId);
    if (stillAfter?.livePhotoVideoId != targetId || !await _isQualifiedMotion(scope, api, targetId, expected)) {
      return null;
    }
    return targetId;
  }

  Future<bool> _isQualifiedMotion(
    ArchiveScope scope,
    PhotosArchiveApiRepository api,
    String videoId,
    String expectedChecksum,
  ) async {
    final video = await api.getAsset(videoId);
    return video != null && video.isEligibleFor(scope.userId) && video.checksum == expectedChecksum;
  }

  Future<_AlbumMappings> _syncAlbumMappings(
    ArchiveScope scope,
    ArchiveTaskGuard guard,
    PhotosArchiveApiRepository api,
  ) async {
    final records = await _repository.getAlbums(scope.sourceScopeId);
    final localAlbums = {for (final album in await _repository.getLocalAlbums()) album.id: album};
    final claimed = records.map((r) => r.remoteAlbumId).nonNulls.toSet();
    final active = <String, String>{};
    final missing = <String>{};

    for (final record in records.where((r) => r.selected)) {
      guard.check();
      final local = localAlbums[record.albumLocalId];
      if (local == null) {
        if (record.state != ArchiveAlbumState.localDeleted) {
          await _upsertAlbum(guard, record.copyWith(state: ArchiveAlbumState.localDeleted));
        }
        continue;
      }
      if (record.state == ArchiveAlbumState.remoteMissing) {
        missing.add(record.albumLocalId);
        continue;
      }

      final remoteAlbumId = record.remoteAlbumId;
      if (remoteAlbumId != null) {
        final remote = await api.getAlbum(remoteAlbumId);
        if (remote == null) {
          missing.add(record.albumLocalId);
          await _upsertAlbum(guard, record.copyWith(state: ArchiveAlbumState.remoteMissing));
          continue;
        }
        var pushedName = record.lastPushedName;
        if (local.name != remote.name && remote.name == record.lastPushedName) {
          guard.check();
          await api.renameAlbum(remoteAlbumId, local.name);
          pushedName = local.name;
        }
        await _upsertAlbum(
          guard,
          record.copyWith(lastLocalName: local.name, lastPushedName: pushedName, state: ArchiveAlbumState.active),
        );
        active[record.albumLocalId] = remoteAlbumId;
        continue;
      }

      ArchiveRemoteAlbum? target;
      final linked = local.linkedRemoteAlbumId;
      if (linked != null && !claimed.contains(linked)) {
        final remote = await api.getAlbum(linked);
        if (remote != null && remote.ownerId == scope.userId) {
          target = remote;
        }
      }
      if (target == null) {
        guard.check();
        target = await api.createAlbum(local.name);
        guard.check();
      }
      claimed.add(target.id);
      await _upsertAlbum(
        guard,
        record.copyWith(
          remoteAlbumId: target.id,
          lastLocalName: local.name,
          lastPushedName: target.name,
          state: ArchiveAlbumState.active,
        ),
      );
      active[record.albumLocalId] = target.id;
    }
    return _AlbumMappings(active, missing);
  }

  Future<void> _upsertAlbum(ArchiveTaskGuard guard, ArchiveAlbumRecord record) => _repository.transaction(() async {
    guard.check();
    await _repository.upsertAlbum(record);
  });

  Future<void> _addAlbumMemberships(
    ArchiveTaskGuard guard,
    PhotosArchiveApiRepository api,
    List<_AssetWork> works,
    Map<String, String> activeAlbums,
    Set<String> missingAlbums,
  ) async {
    final byAlbum = <String, List<_AssetWork>>{};
    for (final work in works) {
      if (!work.manifest.found) {
        continue;
      }
      for (final album in work.manifest.albums) {
        if (missingAlbums.contains(album.id)) {
          work.blockReason ??= ArchiveBlockReason.albumRemoteMissing;
        }
        final remoteAlbumId = activeAlbums[album.id];
        if (remoteAlbumId != null) {
          byAlbum.putIfAbsent(remoteAlbumId, () => []).add(work);
        }
      }
    }
    for (final entry in byAlbum.entries) {
      guard.check();
      try {
        final statuses = await api.addAssetsToAlbum(entry.key, entry.value.map((w) => w.uploaded.remoteId).toList());
        guard.check();
        for (final work in entry.value) {
          if (statuses[work.uploaded.remoteId] == ArchiveAlbumAddStatus.failed) {
            work.blockReason ??= ArchiveBlockReason.albumNotConfirmed;
          }
        }
      } on ArchiveApiException catch (error) {
        for (final work in entry.value) {
          work.lastError = error.toString();
          work.blockReason ??= ArchiveBlockReason.albumNotConfirmed;
        }
      }
    }
  }

  Future<ArchiveAssetRecord> _writeProvisionalSnapshot(
    ArchiveScope scope,
    ArchiveTaskGuard guard,
    PhotosArchiveApiRepository api,
    _AssetWork work,
    Map<String, String> activeAlbums,
  ) async {
    final previous = work.previous;
    var revision = previous.provisionalRevision;
    var contentHash = previous.provisionalContentHash;
    final restored = previous.deletionState != ArchiveDeletionState.none && work.manifest.found;
    var syncedHash = restored ? null : previous.provisionalSyncedHash;
    var blockReason = work.blockReason;
    var lastError = work.lastError;
    var retryable = blockReason == ArchiveBlockReason.networkError;

    if (work.manifest.found) {
      final content = archiveSnapshotContent(
        ArchiveSnapshotInput(
          sourceScopeId: scope.sourceScopeId,
          localId: work.uploaded.localId,
          cloudId: work.uploaded.cloudId,
          manifest: work.manifest,
          plan: work.plan,
          remoteId: work.uploaded.remoteId,
          motionRemoteId: work.motionRemoteId,
          archiveSelected: work.archiveSelected,
          archiveSelectedAt: work.archiveSelectedAt,
          archiveAlbumRemoteIds: {
            for (final album in work.manifest.albums)
              if (activeAlbums[album.id] != null) album.id: activeAlbums[album.id]!,
          },
        ),
      );
      final hash = archiveSnapshotContentHash(content);
      if (hash != contentHash) {
        revision++;
        contentHash = hash;
      }
      if (syncedHash != hash) {
        final document = archiveSnapshotDocument(
          content,
          revision: revision,
          capturedAt: _now(),
          appVersion: _appVersion,
        );
        final key = archiveMetadataKey(previous.sourceAssetKey);
        try {
          guard.check();
          await api.putMetadata(work.uploaded.remoteId, key, document);
          guard.check();
          final readback = await api.getMetadata(work.uploaded.remoteId, key);
          if (archiveSnapshotMatches(readback, document)) {
            syncedHash = hash;
          } else {
            blockReason ??= ArchiveBlockReason.snapshotNotSynced;
          }
        } on ArchiveApiException catch (error) {
          lastError = error.toString();
          retryable = error.isRetryable;
          blockReason ??= error.isRetryable ? ArchiveBlockReason.networkError : ArchiveBlockReason.remoteRejected;
        }
      }
    }

    final attempts = retryable ? previous.attempts + 1 : 0;
    final record = ArchiveAssetRecord(
      sourceScopeId: scope.sourceScopeId,
      localId: work.uploaded.localId,
      serverProfileId: scope.profileId,
      sourceAssetKey: previous.sourceAssetKey,
      remoteId: work.uploaded.remoteId,
      motionRemoteId: work.motionRemoteId ?? (work.plan.isLivePhoto ? null : previous.motionRemoteId),
      classification: work.plan.classification,
      manifestFingerprint: archiveManifestFingerprint(work.manifest),
      photosSnapshotFingerprint: archivePhotosSnapshotFingerprint(work.manifest),
      provisionalRevision: revision,
      provisionalContentHash: contentHash,
      provisionalSyncedHash: syncedHash,
      photosFavoriteLastSeen: _favoriteLastSeen(work),
      archiveSelected: work.archiveSelected,
      archiveSelectedAt: work.archiveSelectedAt,
      lastL3At: previous.lastL3At,
      lastL3Result: previous.lastL3Result,
      blockReason: blockReason,
      lastError: lastError,
      attempts: attempts,
      nextAttemptAt: retryable && attempts <= kArchiveMaxAttempts
          ? _now().add(kArchiveRetryBackoff[(attempts - 1).clamp(0, kArchiveRetryBackoff.length - 1)])
          : null,
      deletionState: restored ? ArchiveDeletionState.none : previous.deletionState,
      localDeletedAt: restored ? null : previous.localDeletedAt,
    );
    await _repository.transaction(() async {
      guard.check();
      await _repository.upsertAsset(record);
    });
    return record;
  }
}

bool _favoriteLastSeen(_AssetWork work) {
  final previous = work.previous.photosFavoriteLastSeen;
  if (!work.manifest.found) {
    return previous;
  }
  final edgePending = work.manifest.isFavorite && !previous && !work.favoriteEdgeApplied;
  return edgePending ? previous : work.manifest.isFavorite;
}

class _AlbumMappings {
  final Map<String, String> active;
  final Set<String> missing;

  const _AlbumMappings(this.active, this.missing);
}
