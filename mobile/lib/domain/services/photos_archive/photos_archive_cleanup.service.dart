import 'dart:async';

import 'package:collection/collection.dart';
import 'package:immich_mobile/constants/enums.dart';
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_coordinator.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_scope.service.dart';
import 'package:immich_mobile/domain/utils/photos_archive.utils.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/archive_original_reader.dart';
import 'package:immich_mobile/infrastructure/repositories/photos_archive.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/photos_archive_api.repository.dart';
import 'package:immich_mobile/platform/photos_archive_api.g.dart';
import 'package:logging/logging.dart';
import 'package:uuid/uuid.dart';

typedef ArchiveReaderFactory = Future<ArchiveOriginalReader> Function(ArchiveScope scope);
typedef ArchiveL1Candidates = Future<List<String>> Function(String userId, ArchiveCleanupFilter filter);

const kArchiveBatchMaxItems = 50;
const kArchiveBatchMaxBytes = 2 * 1024 * 1024 * 1024;
const kArchiveProofLifetime = Duration(minutes: 15);
const kArchiveBackgroundLimit = Duration(minutes: 10);

class ArchiveCleanupFilter {
  final DateTime cutoff;
  final AssetKeepType keepMediaType;
  final Set<String> keepAlbumIds;
  final bool keepFavorites;

  const ArchiveCleanupFilter({
    required this.cutoff,
    this.keepMediaType = AssetKeepType.none,
    this.keepAlbumIds = const {},
    this.keepFavorites = false,
  });
}

class ArchiveCleanupPreview {
  final List<String> estimatedEligible;
  final Map<ArchiveBlockReason, int> blockedCounts;
  final int indexMatched;
  final String? stopReason;

  const ArchiveCleanupPreview({
    this.estimatedEligible = const [],
    this.blockedCounts = const {},
    this.indexMatched = 0,
    this.stopReason,
  });
}

class ArchiveCleanupProgress {
  final int batch;
  final int completed;
  final int total;
  final String? currentLocalId;
  final int bytes;
  final int attempt;

  const ArchiveCleanupProgress({
    required this.batch,
    required this.completed,
    required this.total,
    this.currentLocalId,
    this.bytes = 0,
    this.attempt = 1,
  });
}

class ArchiveCleanupOutcome {
  final List<String> deleted;
  final List<String> unknown;
  final Map<String, ArchiveBlockReason> skipped;
  final bool pausedByUser;
  final String? stopReason;

  const ArchiveCleanupOutcome({
    required this.deleted,
    required this.unknown,
    required this.skipped,
    this.pausedByUser = false,
    this.stopReason,
  });
}

class ArchiveCleanupOperation {
  final String operationId;
  final ArchiveTaskGuard guard;
  final List<String> localIds;

  const ArchiveCleanupOperation({required this.operationId, required this.guard, required this.localIds});
}

class _ItemProof {
  final String localId;
  final String remoteId;
  final ArchiveResourcePlan plan;
  final PlatformResourceManifest manifest;
  final ArchiveAssetRecord record;
  final String manifestFingerprint;
  final String photosFingerprint;
  final String? cloudId;
  bool archiveSelected;
  DateTime? archiveSelectedAt;
  bool favoriteLastSeen;
  ArchiveDigest? local;
  ArchiveDigest? remote;
  String? motionRemoteId;
  ArchiveDigest? motionLocal;
  ArchiveDigest? motionRemote;
  Map<String, Object?>? sealedDocument;
  int? sealedRevision;

  _ItemProof({
    required this.localId,
    required this.remoteId,
    required this.plan,
    required this.manifest,
    required this.record,
    required this.manifestFingerprint,
    required this.photosFingerprint,
    required this.cloudId,
  }) : archiveSelected = record.archiveSelected,
       archiveSelectedAt = record.archiveSelectedAt,
       favoriteLastSeen = record.photosFavoriteLastSeen;
}

class _SkipItem implements Exception {
  final ArchiveBlockReason reason;

  const _SkipItem(this.reason);
}

class PhotosArchiveCleanupService {
  final PhotosArchiveScopeService _scopeService;
  final PhotosArchiveRepository _repository;
  final PhotosArchiveApi _nativeApi;
  final ArchiveApiFactory _apiFactory;
  final ArchiveReaderFactory _readerFactory;
  final ArchiveL1Candidates _l1Candidates;
  final Future<bool> Function() _syncBeforeCleanup;
  final Future<bool> Function() _serverSupportsArchive;
  final String _appVersion;
  final DateTime Function() _now;
  final PhotosArchiveCoordinator _coordinator;
  final Logger _log = Logger('PhotosArchiveCleanupService');

  ArchiveCleanupOperation? _current;
  bool _runInProgress = false;
  DateTime? _pausedAt;
  bool _batchInvalidated = false;

  PhotosArchiveCleanupService({
    required this._coordinator,
    required this._scopeService,
    required this._repository,
    required this._nativeApi,
    required this._apiFactory,
    required this._readerFactory,
    required this._l1Candidates,
    required this._syncBeforeCleanup,
    required this._serverSupportsArchive,
    required this._appVersion,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  bool get isRunning => _current != null;

  void onAppPaused() => _pausedAt = _now();

  void onAppResumed() {
    final pausedAt = _pausedAt;
    _pausedAt = null;
    if (pausedAt != null && _now().difference(pausedAt) > kArchiveBackgroundLimit) {
      _batchInvalidated = true;
    }
  }

  Future<void> cancel() async {
    final current = _current;
    current?.guard.cancel();
    _batchInvalidated = true;
    await _nativeApi.cancelHash();
    if (current != null && !_runInProgress) {
      _current = null;
      await _repository.updateOperationState(current.operationId, 'cancelled');
      await _coordinator.endCleanup();
    }
  }

  Future<(ArchiveScope?, String?)> _preconditions() async {
    if (!_scopeService.isEnabled) {
      return (null, 'disabled');
    }
    if (!await _serverSupportsArchive()) {
      return (null, 'serverUnsupported');
    }
    final authorization = await _nativeApi.getAuthorizationStatus();
    if (authorization != kArchiveAuthorized) {
      return (null, 'noFullAccess');
    }
    final scope = await _scopeService.resolve(authorization: authorization);
    if (scope == null) {
      return (null, 'notLoggedIn');
    }
    if (!await _syncBeforeCleanup()) {
      return (null, 'syncFailed');
    }
    return (scope, null);
  }

  Future<ArchiveCleanupPreview> preview(ArchiveCleanupFilter filter) async {
    await _repository.abandonRunningOperations();
    final (scope, stopReason) = await _preconditions();
    if (scope == null) {
      return ArchiveCleanupPreview(stopReason: stopReason);
    }

    final candidates = await _l1Candidates(scope.userId, filter);
    final eligible = <String>[];
    final blocked = <ArchiveBlockReason, int>{};
    for (final chunk in candidates.slices(200)) {
      final manifests = await _nativeApi.getResourceManifests(chunk);
      for (final manifest in manifests) {
        final plan = classifyArchiveManifest(manifest);
        final record = await _repository.getAsset(scope.sourceScopeId, manifest.assetId);
        final reason = archiveBlockReasonFor(plan.classification) ?? _persistentBlock(record);
        if (reason == null) {
          eligible.add(manifest.assetId);
        } else {
          blocked[reason] = (blocked[reason] ?? 0) + 1;
        }
      }
    }
    return ArchiveCleanupPreview(estimatedEligible: eligible, blockedCounts: blocked, indexMatched: candidates.length);
  }

  ArchiveBlockReason? _persistentBlock(ArchiveAssetRecord? record) {
    if (record == null || record.remoteId == null) {
      return ArchiveBlockReason.notUploaded;
    }
    return switch (record.blockReason) {
      ArchiveBlockReason.albumRemoteMissing ||
      ArchiveBlockReason.livePhotoMotionMissing ||
      ArchiveBlockReason.remoteNotEligible ||
      ArchiveBlockReason.remoteMismatch => record.blockReason,
      _ => null,
    };
  }

  Future<ArchiveCleanupOperation> start({required List<String> localIds, required int confirmedCount}) async {
    if (_current != null) {
      throw StateError('A cleanup operation is already running');
    }
    if (localIds.isEmpty || confirmedCount != localIds.length) {
      throw ArgumentError('The confirmed count must equal the number of items to clean up');
    }
    await _coordinator.beginCleanup();
    final ArchiveCleanupOperation operation;
    try {
      final (scope, stopReason) = await _preconditions();
      if (scope == null) {
        throw ArchiveScopeChangedException(stopReason ?? 'preconditions failed');
      }
      operation = ArchiveCleanupOperation(
        operationId: const Uuid().v4(),
        guard: ArchiveTaskGuard(scope),
        localIds: List.unmodifiable(localIds),
      );
      await _repository.createOperation(
        operationId: operation.operationId,
        scope: scope,
        authorization: kArchiveAuthorized,
      );
    } catch (_) {
      await _coordinator.endCleanup();
      rethrow;
    }
    _current = operation;
    _batchInvalidated = false;
    _pausedAt = null;
    return operation;
  }

  Future<ArchiveCleanupOutcome> run(
    ArchiveCleanupOperation operation, {
    void Function(ArchiveCleanupProgress progress)? onProgress,
  }) async {
    final deleted = <String>[];
    final unknown = <String>[];
    final skipped = <String, ArchiveBlockReason>{};
    final guard = operation.guard;
    final scope = guard.scope;
    String? stopReason;
    var pausedByUser = false;
    _runInProgress = true;

    try {
      guard.check();
      final api = await _apiFactory(scope);
      final reader = await _readerFactory(scope);
      final queue = [...operation.localIds];
      var batchIndex = 0;
      while (queue.isNotEmpty) {
        guard.check();
        batchIndex++;
        final batchIds = queue.take(kArchiveBatchMaxItems).toList();
        queue.removeRange(0, batchIds.length);
        final result = await _runBatch(
          operation: operation,
          batchId: '$batchIndex',
          batchIds: batchIds,
          api: api,
          reader: reader,
          overflow: queue,
          onProgress: onProgress == null
              ? null
              : (completed, current, bytes, attempt) => onProgress(
                  ArchiveCleanupProgress(
                    batch: batchIndex,
                    completed: deleted.length + unknown.length + skipped.length + completed,
                    total: operation.localIds.length,
                    currentLocalId: current,
                    bytes: bytes,
                    attempt: attempt,
                  ),
                ),
        );
        deleted.addAll(result.deleted);
        unknown.addAll(result.unknown);
        skipped.addAll(result.skipped);
        if (result.pausedByUser) {
          pausedByUser = true;
          for (final id in queue) {
            skipped[id] = ArchiveBlockReason.proofExpired;
          }
          break;
        }
      }
      await _repository.updateOperationState(operation.operationId, pausedByUser ? 'paused' : 'completed');
    } on ArchiveScopeChangedException catch (error) {
      stopReason = error.reason;
      for (final id in operation.localIds) {
        if (!deleted.contains(id) && !unknown.contains(id)) {
          skipped.putIfAbsent(id, () => ArchiveBlockReason.scopeChanged);
        }
      }
      await _repository.updateOperationState(operation.operationId, 'stopped');
    } finally {
      _runInProgress = false;
      if (identical(_current, operation)) {
        _current = null;
      }
      await _coordinator.endCleanup();
    }
    return ArchiveCleanupOutcome(
      deleted: deleted,
      unknown: unknown,
      skipped: skipped,
      pausedByUser: pausedByUser,
      stopReason: stopReason,
    );
  }

  Future<ArchiveCleanupOutcome> _runBatch({
    required ArchiveCleanupOperation operation,
    required String batchId,
    required List<String> batchIds,
    required PhotosArchiveApiRepository api,
    required ArchiveOriginalReader reader,
    required List<String> overflow,
    void Function(int completed, String? current, int bytes, int attempt)? onProgress,
  }) async {
    final guard = operation.guard;
    final scope = guard.scope;
    final skipped = <String, ArchiveBlockReason>{};
    _batchInvalidated = false;

    final uploaded = {
      for (final asset in await _repository.getUploadedAssets(scope.userId, localIds: batchIds)) asset.localId: asset,
    };
    final manifestsA = {
      for (final manifest in await _nativeApi.getResourceManifests(batchIds)) manifest.assetId: manifest,
    };

    final proofs = <_ItemProof>[];
    for (final localId in batchIds) {
      final manifest = manifestsA[localId];
      final asset = uploaded[localId];
      final record = await _repository.getAsset(scope.sourceScopeId, localId);
      if (manifest == null) {
        skipped[localId] = ArchiveBlockReason.notFound;
        continue;
      }
      final plan = classifyArchiveManifest(manifest);
      final classificationBlock = archiveBlockReasonFor(plan.classification);
      if (classificationBlock != null) {
        skipped[localId] = classificationBlock;
        continue;
      }
      if (asset == null || record == null) {
        skipped[localId] = ArchiveBlockReason.notUploaded;
        continue;
      }
      proofs.add(
        _ItemProof(
          localId: localId,
          remoteId: asset.remoteId,
          plan: plan,
          manifest: manifest,
          record: record,
          manifestFingerprint: archiveManifestFingerprint(manifest),
          photosFingerprint: archivePhotosSnapshotFingerprint(manifest),
          cloudId: asset.cloudId,
        ),
      );
    }

    DateTime? firstL3At;
    var batchBytes = 0;
    final verified = <_ItemProof>[];
    for (var index = 0; index < proofs.length; index++) {
      final proof = proofs[index];
      if (verified.isNotEmpty && batchBytes >= kArchiveBatchMaxBytes) {
        overflow.insertAll(0, proofs.skip(index).map((p) => p.localId));
        break;
      }
      guard.check();
      onProgress?.call(verified.length + skipped.length, proof.localId, 0, 1);
      try {
        await _verifyContent(scope, guard, api, reader, proof, (bytes, attempt) {
          onProgress?.call(verified.length + skipped.length, proof.localId, bytes, attempt);
        });
        firstL3At ??= _now();
        batchBytes += proof.local!.byteCount + (proof.motionLocal?.byteCount ?? 0);
        verified.add(proof);
      } on _SkipItem catch (skip) {
        skipped[proof.localId] = skip.reason;
      } on ArchiveApiException catch (error) {
        _log.warning('Verification failed for ${proof.localId}', error);
        skipped[proof.localId] = ArchiveBlockReason.verifyFailed;
      }
      await _recordBatchItem(operation, batchId, proof, firstL3At: firstL3At, blockReason: skipped[proof.localId]);
    }

    final sealed = <_ItemProof>[];
    for (final proof in verified) {
      try {
        await _sealSnapshot(scope, guard, api, operation, batchId, proof);
        await _repository.upsertAsset(_withDeletion(proof.record, ArchiveDeletionState.none, proof));
        sealed.add(proof);
      } on _SkipItem catch (skip) {
        skipped[proof.localId] = skip.reason;
      } on ArchiveApiException {
        skipped[proof.localId] = ArchiveBlockReason.snapshotNotSynced;
      }
    }

    final albumConfirmed = await _confirmAlbums(scope, guard, api, sealed, skipped);

    final ready = await _finalRecheck(scope, guard, api, albumConfirmed, skipped, firstL3At);
    for (final proof in albumConfirmed) {
      await _recordBatchItem(
        operation,
        batchId,
        proof,
        firstL3At: firstL3At,
        sealedReadbackOk: true,
        albumAckOk: true,
        finalRecheckOk: ready.contains(proof),
        blockReason: skipped[proof.localId],
      );
    }
    if (ready.isEmpty) {
      return ArchiveCleanupOutcome(deleted: const [], unknown: const [], skipped: skipped);
    }

    guard.check();
    final result = await _nativeApi.deleteAssets(ready.map((p) => p.localId).toList(), {
      for (final proof in ready) proof.localId: proof.manifest.modificationDateMs ?? -1,
    });
    final deleted = <String>[];
    final unknown = <String>[];
    var pausedByUser = false;
    for (final proof in ready) {
      if (result.changedBefore.contains(proof.localId)) {
        skipped[proof.localId] = ArchiveBlockReason.photosChanged;
        continue;
      }
      final verdict = archiveDeleteVerdict(result, proof.localId);
      switch (verdict) {
        case ArchiveDeleteVerdict.deleted:
          deleted.add(proof.localId);
        case ArchiveDeleteVerdict.none:
          pausedByUser = true;
          skipped[proof.localId] = ArchiveBlockReason.proofExpired;
        case ArchiveDeleteVerdict.unknown:
          unknown.add(proof.localId);
      }
      await _recordBatchItem(
        operation,
        batchId,
        proof,
        firstL3At: firstL3At,
        sealedReadbackOk: true,
        albumAckOk: true,
        finalRecheckOk: true,
        deleteResult: verdict.name,
      );
      await _repository.upsertAsset(
        _withDeletion(
          proof.record,
          verdict == ArchiveDeleteVerdict.deleted
              ? ArchiveDeletionState.deleted
              : verdict == ArchiveDeleteVerdict.unknown
              ? ArchiveDeletionState.unknown
              : ArchiveDeletionState.none,
          proof,
        ),
      );
    }
    if (deleted.isNotEmpty) {
      await _repository.deleteLocalAssets(deleted);
    }
    return ArchiveCleanupOutcome(deleted: deleted, unknown: unknown, skipped: skipped, pausedByUser: pausedByUser);
  }

  ArchiveAssetRecord _withDeletion(ArchiveAssetRecord record, ArchiveDeletionState state, _ItemProof proof) =>
      ArchiveAssetRecord(
        sourceScopeId: record.sourceScopeId,
        localId: record.localId,
        serverProfileId: record.serverProfileId,
        sourceAssetKey: record.sourceAssetKey,
        remoteId: proof.remoteId,
        motionRemoteId: proof.motionRemoteId ?? record.motionRemoteId,
        classification: proof.plan.classification,
        manifestFingerprint: proof.manifestFingerprint,
        photosSnapshotFingerprint: proof.photosFingerprint,
        provisionalRevision: proof.sealedRevision ?? record.provisionalRevision,
        provisionalContentHash: null,
        provisionalSyncedHash: null,
        photosFavoriteLastSeen: proof.favoriteLastSeen,
        archiveSelected: proof.archiveSelected,
        archiveSelectedAt: proof.archiveSelectedAt,
        lastL3At: _now(),
        lastL3Result: 'sealed',
        blockReason: record.blockReason,
        lastError: record.lastError,
        attempts: record.attempts,
        nextAttemptAt: record.nextAttemptAt,
        deletionState: state,
        localDeletedAt: state == ArchiveDeletionState.deleted ? _now() : record.localDeletedAt,
      );

  Future<void> _recordBatchItem(
    ArchiveCleanupOperation operation,
    String batchId,
    _ItemProof proof, {
    DateTime? firstL3At,
    bool? sealedReadbackOk,
    bool? albumAckOk,
    bool? finalRecheckOk,
    String? deleteResult,
    ArchiveBlockReason? blockReason,
  }) => _repository.upsertBatchItem(
    ArchiveBatchItemUpdate(
      operationId: operation.operationId,
      batchId: batchId,
      localId: proof.localId,
      manifestFingerprint: proof.manifestFingerprint,
      photosSnapshotFingerprint: proof.photosFingerprint,
      local: proof.local,
      remote: proof.remote,
      motionLocal: proof.motionLocal,
      motionRemote: proof.motionRemote,
      firstL3At: firstL3At,
      sealedRevision: proof.sealedRevision,
      sealedReadbackOk: sealedReadbackOk,
      albumAckOk: albumAckOk,
      finalRecheckOk: finalRecheckOk,
      deleteResult: deleteResult,
      blockReason: blockReason?.name,
    ),
  );

  Future<ArchiveDigest> _localDigest(String localId, String kind) async {
    final allowICloud = Store.get(StoreKey.photosArchiveAllowICloudDownload, false);
    final hash = await _nativeApi.hashResource(localId, kind, allowICloud);
    final sha1 = hash.sha1;
    if (sha1 == null) {
      if (hash.errorCode == 'READ_FAILED' && !allowICloud) {
        throw const _SkipItem(ArchiveBlockReason.iCloudOnlyNotAllowed);
      }
      if (hash.errorCode == 'HASH_CANCELLED') {
        throw const ArchiveScopeChangedException('cancelled');
      }
      throw const _SkipItem(ArchiveBlockReason.verifyFailed);
    }
    return ArchiveDigest(sha1: sha1, byteCount: hash.byteCount);
  }

  Future<ArchiveDigest> _remoteDigest(
    ArchiveScope scope,
    ArchiveTaskGuard guard,
    ArchiveOriginalReader reader,
    String remoteId,
    void Function(int bytes, int attempt) onBytes,
  ) async {
    try {
      return await reader.digest(
        scope,
        remoteId,
        cancellation: guard.cancellation,
        onProgress: (bytes, _, attempt) => onBytes(bytes, attempt),
      );
    } on ArchiveRemoteReadException catch (error) {
      if (guard.isCancelled) {
        throw const ArchiveScopeChangedException('cancelled');
      }
      _log.warning('Original read failed for $remoteId: ${error.reason}');
      throw const _SkipItem(ArchiveBlockReason.verifyFailed);
    }
  }

  Future<ArchiveRemoteAsset> _eligibleRemote(ArchiveScope scope, PhotosArchiveApiRepository api, String id) async {
    final remote = await api.getAsset(id);
    if (remote == null || !remote.isEligibleFor(scope.userId)) {
      throw const _SkipItem(ArchiveBlockReason.remoteNotEligible);
    }
    return remote;
  }

  Future<void> _verifyContent(
    ArchiveScope scope,
    ArchiveTaskGuard guard,
    PhotosArchiveApiRepository api,
    ArchiveOriginalReader reader,
    _ItemProof proof,
    void Function(int bytes, int attempt) onBytes,
  ) async {
    final still = await _eligibleRemote(scope, api, proof.remoteId);
    await _confirmFavoriteEdge(guard, api, proof, still);
    final local = await _localDigest(proof.localId, proof.plan.primaryKind!);
    final remote = await _remoteDigest(scope, guard, reader, proof.remoteId, onBytes);
    proof.local = local;
    proof.remote = remote;
    if (local != remote || local.sha1 != still.checksum) {
      throw const _SkipItem(ArchiveBlockReason.remoteMismatch);
    }

    if (!proof.plan.isLivePhoto) {
      return;
    }
    final motionId = still.livePhotoVideoId;
    if (motionId == null) {
      throw const _SkipItem(ArchiveBlockReason.livePhotoMotionMissing);
    }
    final video = await _eligibleRemote(scope, api, motionId);
    final motionLocal = await _localDigest(proof.localId, proof.plan.pairedVideoKind!);
    final motionRemote = await _remoteDigest(scope, guard, reader, motionId, onBytes);
    proof.motionRemoteId = motionId;
    proof.motionLocal = motionLocal;
    proof.motionRemote = motionRemote;
    if (motionLocal != motionRemote || motionLocal.sha1 != video.checksum) {
      throw const _SkipItem(ArchiveBlockReason.remoteMismatch);
    }
  }

  Future<void> _confirmFavoriteEdge(
    ArchiveTaskGuard guard,
    PhotosArchiveApiRepository api,
    _ItemProof proof,
    ArchiveRemoteAsset still,
  ) async {
    final syncFavorites = Store.get(StoreKey.photosArchiveSyncFavorites, true);
    final edgePending = syncFavorites && proof.manifest.isFavorite && !proof.record.photosFavoriteLastSeen;
    if (!edgePending) {
      if (syncFavorites) {
        proof.favoriteLastSeen = proof.manifest.isFavorite;
      }
      return;
    }
    if (!still.isFavorite) {
      try {
        guard.check();
        await api.setFavorite(proof.remoteId);
        guard.check();
      } on ArchiveApiException {
        throw const _SkipItem(ArchiveBlockReason.favoriteNotSynced);
      }
      final confirmed = await api.getAsset(proof.remoteId);
      if (confirmed == null || !confirmed.isFavorite) {
        throw const _SkipItem(ArchiveBlockReason.favoriteNotSynced);
      }
    }
    proof.archiveSelected = true;
    proof.archiveSelectedAt ??= _now();
    proof.favoriteLastSeen = true;
  }

  Future<Map<String, String>> _activeArchiveAlbums(ArchiveScope scope) async {
    final albums = await _repository.getAlbums(scope.sourceScopeId);
    return {
      for (final album in albums)
        if (album.selected && album.state == ArchiveAlbumState.active && album.remoteAlbumId != null)
          album.albumLocalId: album.remoteAlbumId!,
    };
  }

  Future<void> _sealSnapshot(
    ArchiveScope scope,
    ArchiveTaskGuard guard,
    PhotosArchiveApiRepository api,
    ArchiveCleanupOperation operation,
    String batchId,
    _ItemProof proof,
  ) async {
    final activeAlbums = await _activeArchiveAlbums(scope);
    final content = archiveSnapshotContent(
      ArchiveSnapshotInput(
        sourceScopeId: scope.sourceScopeId,
        localId: proof.localId,
        cloudId: proof.cloudId,
        manifest: proof.manifest,
        plan: proof.plan,
        remoteId: proof.remoteId,
        motionRemoteId: proof.motionRemoteId,
        archiveSelected: proof.archiveSelected,
        archiveSelectedAt: proof.archiveSelectedAt,
        archiveAlbumRemoteIds: {
          for (final album in proof.manifest.albums)
            if (activeAlbums[album.id] != null) album.id: activeAlbums[album.id]!,
        },
      ),
      seal: ArchiveSealInfo(
        operationId: operation.operationId,
        batchId: batchId,
        sealedAt: _now(),
        resources: [
          ArchiveSealedResource(kind: proof.plan.primaryKind!, digest: proof.local!),
          if (proof.plan.isLivePhoto)
            ArchiveSealedResource(kind: proof.plan.pairedVideoKind!, digest: proof.motionLocal!),
        ],
      ),
    );
    final revision = proof.record.provisionalRevision + 1;
    final document = archiveSnapshotDocument(content, revision: revision, capturedAt: _now(), appVersion: _appVersion);
    final key = archiveMetadataKey(proof.record.sourceAssetKey);
    guard.check();
    await api.putMetadata(proof.remoteId, key, document);
    guard.check();
    final readback = await api.getMetadata(proof.remoteId, key);
    if (!archiveSnapshotMatches(readback, document)) {
      throw const _SkipItem(ArchiveBlockReason.snapshotNotSynced);
    }
    proof.sealedDocument = document;
    proof.sealedRevision = revision;
  }

  Future<List<_ItemProof>> _confirmAlbums(
    ArchiveScope scope,
    ArchiveTaskGuard guard,
    PhotosArchiveApiRepository api,
    List<_ItemProof> proofs,
    Map<String, ArchiveBlockReason> skipped,
  ) async {
    final records = {
      for (final album in await _repository.getAlbums(scope.sourceScopeId))
        if (album.selected) album.albumLocalId: album,
    };
    final failed = <String>{};
    final byAlbum = <String, List<_ItemProof>>{};
    for (final proof in proofs) {
      for (final album in proof.manifest.albums) {
        final record = records[album.id];
        if (record == null) {
          continue;
        }
        final remoteAlbumId = record.remoteAlbumId;
        if (record.state != ArchiveAlbumState.active || remoteAlbumId == null) {
          failed.add(proof.localId);
          skipped[proof.localId] = ArchiveBlockReason.albumRemoteMissing;
          continue;
        }
        byAlbum.putIfAbsent(remoteAlbumId, () => []).add(proof);
      }
    }
    for (final entry in byAlbum.entries) {
      guard.check();
      Map<String, ArchiveAlbumAddStatus> statuses;
      try {
        statuses = await api.addAssetsToAlbum(entry.key, entry.value.map((p) => p.remoteId).toList());
      } on ArchiveApiException {
        statuses = const {};
      }
      guard.check();
      for (final proof in entry.value) {
        final status = statuses[proof.remoteId];
        if (status != ArchiveAlbumAddStatus.added && status != ArchiveAlbumAddStatus.duplicate) {
          failed.add(proof.localId);
          skipped.putIfAbsent(proof.localId, () => ArchiveBlockReason.albumNotConfirmed);
        }
      }
    }
    return proofs.where((proof) => !failed.contains(proof.localId)).toList();
  }

  Future<List<_ItemProof>> _finalRecheck(
    ArchiveScope scope,
    ArchiveTaskGuard guard,
    PhotosArchiveApiRepository api,
    List<_ItemProof> proofs,
    Map<String, ArchiveBlockReason> skipped,
    DateTime? firstL3At,
  ) async {
    if (proofs.isEmpty) {
      return const [];
    }
    guard.check();
    final batchExpired = _batchInvalidated || firstL3At == null || _now().difference(firstL3At) > kArchiveProofLifetime;
    if (batchExpired) {
      for (final proof in proofs) {
        skipped[proof.localId] = ArchiveBlockReason.proofExpired;
      }
      return const [];
    }
    if (await _nativeApi.getAuthorizationStatus() != kArchiveAuthorized) {
      for (final proof in proofs) {
        skipped[proof.localId] = ArchiveBlockReason.noFullAccess;
      }
      return const [];
    }

    final manifests = {
      for (final manifest in await _nativeApi.getResourceManifests(proofs.map((p) => p.localId).toList()))
        manifest.assetId: manifest,
    };
    final ready = <_ItemProof>[];
    for (final proof in proofs) {
      if (!_sourceUnchanged(proof, manifests[proof.localId])) {
        skipped[proof.localId] = ArchiveBlockReason.photosChanged;
        continue;
      }
      try {
        final still = await _eligibleRemote(scope, api, proof.remoteId);
        if (still.checksum != proof.local!.sha1) {
          throw const _SkipItem(ArchiveBlockReason.remoteMismatch);
        }
        if (proof.plan.isLivePhoto) {
          if (still.livePhotoVideoId != proof.motionRemoteId) {
            throw const _SkipItem(ArchiveBlockReason.livePhotoMotionMissing);
          }
          final video = await _eligibleRemote(scope, api, proof.motionRemoteId!);
          if (video.checksum != proof.motionLocal!.sha1) {
            throw const _SkipItem(ArchiveBlockReason.remoteMismatch);
          }
        }
        final readback = await api.getMetadata(proof.remoteId, archiveMetadataKey(proof.record.sourceAssetKey));
        if (!archiveSnapshotMatches(readback, proof.sealedDocument!)) {
          throw const _SkipItem(ArchiveBlockReason.snapshotNotSynced);
        }
        ready.add(proof);
      } on _SkipItem catch (skip) {
        skipped[proof.localId] = skip.reason;
      } on ArchiveApiException {
        skipped[proof.localId] = ArchiveBlockReason.verifyFailed;
      }
    }
    if (ready.isEmpty) {
      return const [];
    }
    guard.check();
    if (await _nativeApi.getAuthorizationStatus() != kArchiveAuthorized) {
      for (final proof in ready) {
        skipped[proof.localId] = ArchiveBlockReason.noFullAccess;
      }
      return const [];
    }
    final latest = {
      for (final manifest in await _nativeApi.getResourceManifests(ready.map((p) => p.localId).toList()))
        manifest.assetId: manifest,
    };
    final unchanged = <_ItemProof>[];
    for (final proof in ready) {
      if (_sourceUnchanged(proof, latest[proof.localId])) {
        unchanged.add(proof);
      } else {
        skipped[proof.localId] = ArchiveBlockReason.photosChanged;
      }
    }
    guard.check();
    if (_batchInvalidated || _now().difference(firstL3At) > kArchiveProofLifetime) {
      for (final proof in unchanged) {
        skipped[proof.localId] = ArchiveBlockReason.proofExpired;
      }
      return const [];
    }
    return unchanged;
  }

  bool _sourceUnchanged(_ItemProof proof, PlatformResourceManifest? manifest) =>
      manifest != null &&
      archiveManifestFingerprint(manifest) == proof.manifestFingerprint &&
      archivePhotosSnapshotFingerprint(manifest) == proof.photosFingerprint &&
      classifyArchiveManifest(manifest).classification == proof.plan.classification;
}
