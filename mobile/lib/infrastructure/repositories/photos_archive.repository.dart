import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:drift/drift.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/data/db/main/table/archive/archive.drift.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:uuid/uuid.dart';

class ArchiveUploadedAsset {
  final String localId;
  final String remoteId;
  final String checksum;
  final String? cloudId;
  final String? remoteLivePhotoVideoId;
  final DateTime createdAt;
  final AssetType type;

  const ArchiveUploadedAsset({
    required this.localId,
    required this.remoteId,
    required this.checksum,
    this.cloudId,
    this.remoteLivePhotoVideoId,
    required this.createdAt,
    required this.type,
  });
}

class ArchiveLocalAlbum {
  final String id;
  final String name;
  final String? linkedRemoteAlbumId;
  final bool isIosSharedAlbum;

  const ArchiveLocalAlbum({
    required this.id,
    required this.name,
    this.linkedRemoteAlbumId,
    required this.isIosSharedAlbum,
  });
}

class ArchiveBatchItemUpdate {
  final String operationId;
  final String batchId;
  final String localId;
  final String? manifestFingerprint;
  final String? photosSnapshotFingerprint;
  final ArchiveDigest? local;
  final ArchiveDigest? remote;
  final ArchiveDigest? motionLocal;
  final ArchiveDigest? motionRemote;
  final DateTime? firstL3At;
  final int? sealedRevision;
  final bool? sealedReadbackOk;
  final bool? albumAckOk;
  final bool? finalRecheckOk;
  final String? deleteResult;
  final String? blockReason;

  const ArchiveBatchItemUpdate({
    required this.operationId,
    required this.batchId,
    required this.localId,
    this.manifestFingerprint,
    this.photosSnapshotFingerprint,
    this.local,
    this.remote,
    this.motionLocal,
    this.motionRemote,
    this.firstL3At,
    this.sealedRevision,
    this.sealedReadbackOk,
    this.albumAckOk,
    this.finalRecheckOk,
    this.deleteResult,
    this.blockReason,
  });
}

class PhotosArchiveRepository {
  final Drift _db;

  const PhotosArchiveRepository(this._db);

  Future<T> transaction<T>(Future<T> Function() action) => _db.transaction(action);

  ArchiveServerProfile _toProfile(ArchiveServerProfileEntityData row) => ArchiveServerProfile(
    profileId: row.profileId,
    loginUrl: row.loginUrlCanonical,
    userId: row.userId,
    endpointAliases: (jsonDecode(row.endpointAliasesJson) as List).cast<String>().toSet(),
    active: row.active,
  );

  Future<ArchiveServerProfile?> getActiveProfile() async {
    final row = await (_db.select(
      _db.archiveServerProfileEntity,
    )..where((p) => p.active.equals(true))).getSingleOrNull();
    return row == null ? null : _toProfile(row);
  }

  Future<ArchiveServerProfile> createActiveProfile({
    required String loginUrl,
    required String userId,
    required Set<String> aliases,
  }) async {
    final profileId = const Uuid().v4();
    await _db.transaction(() async {
      await _db
          .update(_db.archiveServerProfileEntity)
          .write(const ArchiveServerProfileEntityCompanion(active: Value(false)));
      await _db
          .into(_db.archiveServerProfileEntity)
          .insert(
            ArchiveServerProfileEntityCompanion.insert(
              profileId: profileId,
              loginUrlCanonical: loginUrl,
              userId: userId,
              endpointAliasesJson: jsonEncode(aliases.sorted()),
              createdAt: DateTime.now(),
              active: const Value(true),
            ),
          );
    });
    return ArchiveServerProfile(
      profileId: profileId,
      loginUrl: loginUrl,
      userId: userId,
      endpointAliases: aliases,
      active: true,
    );
  }

  Future<void> updateProfileAliases(String profileId, Set<String> aliases) =>
      (_db.update(_db.archiveServerProfileEntity)..where((p) => p.profileId.equals(profileId))).write(
        ArchiveServerProfileEntityCompanion(endpointAliasesJson: Value(jsonEncode(aliases.sorted()))),
      );

  Future<void> deactivateProfiles() =>
      _db.update(_db.archiveServerProfileEntity).write(const ArchiveServerProfileEntityCompanion(active: Value(false)));

  ArchiveAssetRecord _toAsset(ArchiveAssetEntityData row) => ArchiveAssetRecord(
    sourceScopeId: row.sourceScopeId,
    localId: row.localId,
    serverProfileId: row.serverProfileId,
    sourceAssetKey: row.sourceAssetKey,
    remoteId: row.remoteId,
    motionRemoteId: row.motionRemoteId,
    classification: row.classification,
    manifestFingerprint: row.manifestFingerprint,
    photosSnapshotFingerprint: row.photosSnapshotFingerprint,
    provisionalRevision: row.provisionalRevision,
    provisionalContentHash: row.provisionalContentHash,
    provisionalSyncedHash: row.provisionalSyncedHash,
    photosFavoriteLastSeen: row.photosFavoriteLastSeen,
    archiveSelected: row.archiveSelected,
    archiveSelectedAt: row.archiveSelectedAt,
    lastL3At: row.lastL3At,
    lastL3Result: row.lastL3Result,
    blockReason: row.blockReason,
    lastError: row.lastError,
    attempts: row.attempts,
    nextAttemptAt: row.nextAttemptAt,
    deletionState: row.deletionState,
    localDeletedAt: row.localDeletedAt,
  );

  Future<ArchiveAssetRecord?> getAsset(String sourceScopeId, String localId) async {
    final row = await (_db.select(
      _db.archiveAssetEntity,
    )..where((a) => a.sourceScopeId.equals(sourceScopeId) & a.localId.equals(localId))).getSingleOrNull();
    return row == null ? null : _toAsset(row);
  }

  Future<List<ArchiveAssetRecord>> getAssetsForScope(String sourceScopeId) async {
    final rows = await (_db.select(_db.archiveAssetEntity)..where((a) => a.sourceScopeId.equals(sourceScopeId))).get();
    return rows.map(_toAsset).toList();
  }

  Future<void> upsertAsset(ArchiveAssetRecord record) => _db
      .into(_db.archiveAssetEntity)
      .insertOnConflictUpdate(
        ArchiveAssetEntityCompanion(
          sourceScopeId: Value(record.sourceScopeId),
          localId: Value(record.localId),
          serverProfileId: Value(record.serverProfileId),
          sourceAssetKey: Value(record.sourceAssetKey),
          remoteId: Value(record.remoteId),
          motionRemoteId: Value(record.motionRemoteId),
          classification: Value(record.classification),
          manifestFingerprint: Value(record.manifestFingerprint),
          photosSnapshotFingerprint: Value(record.photosSnapshotFingerprint),
          provisionalRevision: Value(record.provisionalRevision),
          provisionalContentHash: Value(record.provisionalContentHash),
          provisionalSyncedHash: Value(record.provisionalSyncedHash),
          photosFavoriteLastSeen: Value(record.photosFavoriteLastSeen),
          archiveSelected: Value(record.archiveSelected),
          archiveSelectedAt: Value(record.archiveSelectedAt),
          lastL3At: Value(record.lastL3At),
          lastL3Result: Value(record.lastL3Result),
          blockReason: Value(record.blockReason),
          lastError: Value(record.lastError),
          attempts: Value(record.attempts),
          nextAttemptAt: Value(record.nextAttemptAt),
          deletionState: Value(record.deletionState),
          localDeletedAt: Value(record.localDeletedAt),
        ),
      );

  Future<List<ArchiveUploadedAsset>> getUploadedAssets(String userId, {Iterable<String>? localIds}) async {
    if (localIds == null) {
      return _uploadedAssets(userId, null);
    }
    final ids = localIds.toSet();
    return [for (final slice in ids.slices(kDriftMaxChunk)) ...await _uploadedAssets(userId, slice)];
  }

  Future<List<ArchiveUploadedAsset>> _uploadedAssets(String userId, List<String>? localIds) async {
    var filter =
        _db.remoteAssetEntity.ownerId.equals(userId) &
        _db.remoteAssetEntity.deletedAt.isNull() &
        _db.localAssetEntity.checksum.isNotNull();
    if (localIds != null) {
      filter = filter & _db.localAssetEntity.id.isIn(localIds);
    }
    final query =
        _db.localAssetEntity.select().join([
            innerJoin(_db.remoteAssetEntity, _db.localAssetEntity.checksum.equalsExp(_db.remoteAssetEntity.checksum)),
          ])
          ..where(filter)
          ..orderBy([OrderingTerm.desc(_db.localAssetEntity.createdAt)]);
    final rows = await query.get();
    final seen = <String>{};
    final result = <ArchiveUploadedAsset>[];
    for (final row in rows) {
      final local = row.readTable(_db.localAssetEntity);
      final remote = row.readTable(_db.remoteAssetEntity);
      if (!seen.add(local.id)) {
        continue;
      }
      result.add(
        ArchiveUploadedAsset(
          localId: local.id,
          remoteId: remote.id,
          checksum: remote.checksum,
          cloudId: local.iCloudId,
          remoteLivePhotoVideoId: remote.livePhotoVideoId,
          createdAt: local.createdAt,
          type: local.type,
        ),
      );
    }
    return result;
  }

  Future<int> countLocalFavorites() async {
    final count = _db.localAssetEntity.id.count();
    final query = _db.selectOnly(_db.localAssetEntity)
      ..addColumns([count])
      ..where(_db.localAssetEntity.isFavorite.equals(true));
    return (await query.getSingle()).read(count) ?? 0;
  }

  Future<String?> findOwnedRemoteIdByChecksum(String userId, String checksum) async {
    final row =
        await (_db.select(_db.remoteAssetEntity)
              ..where((r) => r.ownerId.equals(userId) & r.checksum.equals(checksum) & r.deletedAt.isNull())
              ..limit(1))
            .getSingleOrNull();
    return row?.id;
  }

  Future<List<ArchiveLocalAlbum>> getLocalAlbums() async {
    final rows = await (_db.select(_db.localAlbumEntity)..orderBy([(a) => OrderingTerm.asc(a.name)])).get();
    return rows
        .map(
          (row) => ArchiveLocalAlbum(
            id: row.id,
            name: row.name,
            linkedRemoteAlbumId: row.linkedRemoteAlbumId,
            isIosSharedAlbum: row.isIosSharedAlbum,
          ),
        )
        .toList();
  }

  ArchiveAlbumRecord _toAlbum(ArchiveAlbumEntityData row) => ArchiveAlbumRecord(
    sourceScopeId: row.sourceScopeId,
    albumLocalId: row.albumLocalId,
    serverProfileId: row.serverProfileId,
    selected: row.selected,
    remoteAlbumId: row.remoteAlbumId,
    lastLocalName: row.lastLocalName,
    lastPushedName: row.lastPushedName,
    state: row.state,
  );

  Future<List<ArchiveAlbumRecord>> getAlbums(String sourceScopeId) async {
    final rows = await (_db.select(_db.archiveAlbumEntity)..where((a) => a.sourceScopeId.equals(sourceScopeId))).get();
    return rows.map(_toAlbum).toList();
  }

  Future<void> upsertAlbum(ArchiveAlbumRecord record) => _db
      .into(_db.archiveAlbumEntity)
      .insertOnConflictUpdate(
        ArchiveAlbumEntityCompanion(
          sourceScopeId: Value(record.sourceScopeId),
          albumLocalId: Value(record.albumLocalId),
          serverProfileId: Value(record.serverProfileId),
          selected: Value(record.selected),
          remoteAlbumId: Value(record.remoteAlbumId),
          lastLocalName: Value(record.lastLocalName),
          lastPushedName: Value(record.lastPushedName),
          state: Value(record.state),
        ),
      );

  Future<void> createOperation({
    required String operationId,
    required ArchiveScope scope,
    required String authorization,
  }) {
    final now = DateTime.now();
    return _db
        .into(_db.archiveOperationEntity)
        .insert(
          ArchiveOperationEntityCompanion.insert(
            operationId: operationId,
            serverProfileId: scope.profileId,
            sourceScopeId: scope.sourceScopeId,
            scopeGeneration: scope.generation,
            startedAt: now,
            lastHeartbeatAt: now,
            state: 'running',
            authAtStart: authorization,
          ),
        );
  }

  Future<void> updateOperationState(String operationId, String state) =>
      (_db.update(_db.archiveOperationEntity)..where((o) => o.operationId.equals(operationId))).write(
        ArchiveOperationEntityCompanion(state: Value(state), lastHeartbeatAt: Value(DateTime.now())),
      );

  Future<String?> getOperationState(String operationId) async {
    final row = await (_db.select(
      _db.archiveOperationEntity,
    )..where((o) => o.operationId.equals(operationId))).getSingleOrNull();
    return row?.state;
  }

  Future<void> abandonRunningOperations() => (_db.update(
    _db.archiveOperationEntity,
  )..where((o) => o.state.equals('running'))).write(const ArchiveOperationEntityCompanion(state: Value('abandoned')));

  Future<void> upsertBatchItem(ArchiveBatchItemUpdate update) => _db
      .into(_db.archiveBatchItemEntity)
      .insert(
        ArchiveBatchItemEntityCompanion.insert(
          operationId: update.operationId,
          batchId: update.batchId,
          localId: update.localId,
          manifestFingerprint: Value(update.manifestFingerprint),
          photosSnapshotFingerprint: Value(update.photosSnapshotFingerprint),
          localSha1: Value(update.local?.sha1),
          localBytes: Value(update.local?.byteCount),
          remoteSha1: Value(update.remote?.sha1),
          remoteBytes: Value(update.remote?.byteCount),
          motionLocalSha1: Value(update.motionLocal?.sha1),
          motionLocalBytes: Value(update.motionLocal?.byteCount),
          motionRemoteSha1: Value(update.motionRemote?.sha1),
          motionRemoteBytes: Value(update.motionRemote?.byteCount),
          firstL3At: Value(update.firstL3At),
          sealedRevision: Value(update.sealedRevision),
          sealedReadbackOk: Value(update.sealedReadbackOk ?? false),
          albumAckOk: Value(update.albumAckOk ?? false),
          finalRecheckOk: Value(update.finalRecheckOk ?? false),
          deleteResult: Value(update.deleteResult),
          blockReason: Value(update.blockReason),
        ),
        mode: InsertMode.insertOrReplace,
      );

  Future<Map<String, Object?>?> getRemoteSnapshot(String assetId, String key) async {
    final row = await (_db.select(
      _db.remoteAssetArchiveSnapshotEntity,
    )..where((s) => s.assetId.equals(assetId) & s.key.equals(key))).getSingleOrNull();
    return row == null ? null : jsonDecode(row.valueJson) as Map<String, Object?>;
  }

  Future<Map<String, Map<String, Object?>>> getRemoteSnapshots(String assetId) async {
    final rows =
        await (_db.select(_db.remoteAssetArchiveSnapshotEntity)
              ..where((s) => s.assetId.equals(assetId))
              ..orderBy([(s) => OrderingTerm.asc(s.key)]))
            .get();
    return {for (final row in rows) row.key: jsonDecode(row.valueJson) as Map<String, Object?>};
  }

  Future<List<ArchiveAssetRecord>> getAssetsByLocalId(String profileId, String localId) async {
    final rows = await (_db.select(
      _db.archiveAssetEntity,
    )..where((a) => a.serverProfileId.equals(profileId) & a.localId.equals(localId))).get();
    return rows.map(_toAsset).toList();
  }

  Future<List<ArchiveAssetRecord>> getAssetsByRemoteId(String profileId, String remoteId) async {
    final rows = await (_db.select(
      _db.archiveAssetEntity,
    )..where((a) => a.serverProfileId.equals(profileId) & a.remoteId.equals(remoteId))).get();
    return rows.map(_toAsset).toList();
  }

  Future<List<String>> getRemoteSnapshotKeys(String assetId) async {
    final rows = await (_db.select(
      _db.remoteAssetArchiveSnapshotEntity,
    )..where((s) => s.assetId.equals(assetId))).get();
    return rows.map((row) => row.key).toList();
  }

  Future<void> deleteLocalAssets(List<String> localIds) => _db.batch((batch) {
    for (final slice in localIds.slices(kDriftMaxChunk)) {
      batch.deleteWhere(_db.localAssetEntity, (row) => row.id.isIn(slice));
    }
  });
}
