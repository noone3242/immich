import 'package:drift/drift.dart';
import 'package:immich_mobile/data/db/main/table/remote/asset.dart';
import 'package:immich_mobile/data/db/util/datetime_clamp_type.dart';
import 'package:immich_mobile/data/db/util/defaults_mixin.dart';
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';

class ArchiveServerProfileEntity extends Table with DriftDefaultsMixin {
  const ArchiveServerProfileEntity();

  TextColumn get profileId => text()();

  TextColumn get loginUrlCanonical => text()();

  TextColumn get userId => text()();

  TextColumn get endpointAliasesJson => text()();

  DateTimeColumn get createdAt => customType(clampedDateTime)();

  BoolColumn get active => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {profileId};
}

@TableIndex.sql(
  'CREATE INDEX IF NOT EXISTS idx_archive_asset_profile_remote ON archive_asset_entity (server_profile_id, remote_id)',
)
class ArchiveAssetEntity extends Table with DriftDefaultsMixin {
  const ArchiveAssetEntity();

  TextColumn get sourceScopeId => text()();

  TextColumn get localId => text()();

  TextColumn get serverProfileId => text()();

  TextColumn get sourceAssetKey => text()();

  TextColumn get remoteId => text().nullable()();

  TextColumn get motionRemoteId => text().nullable()();

  IntColumn get classification => intEnum<ArchiveClassification>().nullable()();

  TextColumn get manifestFingerprint => text().nullable()();

  TextColumn get photosSnapshotFingerprint => text().nullable()();

  IntColumn get provisionalRevision => integer().withDefault(const Constant(0))();

  TextColumn get provisionalContentHash => text().nullable()();

  TextColumn get provisionalSyncedHash => text().nullable()();

  BoolColumn get photosFavoriteLastSeen => boolean().withDefault(const Constant(false))();

  BoolColumn get archiveSelected => boolean().withDefault(const Constant(false))();

  DateTimeColumn get archiveSelectedAt => customType(clampedDateTime).nullable()();

  DateTimeColumn get lastL3At => customType(clampedDateTime).nullable()();

  TextColumn get lastL3Result => text().nullable()();

  IntColumn get blockReason => intEnum<ArchiveBlockReason>().nullable()();

  TextColumn get lastError => text().nullable()();

  IntColumn get attempts => integer().withDefault(const Constant(0))();

  DateTimeColumn get nextAttemptAt => customType(clampedDateTime).nullable()();

  IntColumn get deletionState => intEnum<ArchiveDeletionState>().withDefault(const Constant(0))();

  DateTimeColumn get localDeletedAt => customType(clampedDateTime).nullable()();

  @override
  Set<Column> get primaryKey => {sourceScopeId, localId};
}

class ArchiveAlbumEntity extends Table with DriftDefaultsMixin {
  const ArchiveAlbumEntity();

  TextColumn get sourceScopeId => text()();

  TextColumn get albumLocalId => text()();

  TextColumn get serverProfileId => text()();

  BoolColumn get selected => boolean().withDefault(const Constant(false))();

  TextColumn get remoteAlbumId => text().nullable()();

  TextColumn get lastLocalName => text()();

  TextColumn get lastPushedName => text().nullable()();

  IntColumn get state => intEnum<ArchiveAlbumState>().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {sourceScopeId, albumLocalId};
}

class ArchiveOperationEntity extends Table with DriftDefaultsMixin {
  const ArchiveOperationEntity();

  TextColumn get operationId => text()();

  TextColumn get serverProfileId => text()();

  TextColumn get sourceScopeId => text()();

  IntColumn get scopeGeneration => integer()();

  DateTimeColumn get startedAt => customType(clampedDateTime)();

  DateTimeColumn get lastHeartbeatAt => customType(clampedDateTime)();

  TextColumn get state => text()();

  TextColumn get authAtStart => text()();

  @override
  Set<Column> get primaryKey => {operationId};
}

class ArchiveBatchItemEntity extends Table with DriftDefaultsMixin {
  const ArchiveBatchItemEntity();

  TextColumn get operationId => text()();

  TextColumn get batchId => text()();

  TextColumn get localId => text()();

  TextColumn get manifestFingerprint => text().nullable()();

  TextColumn get photosSnapshotFingerprint => text().nullable()();

  TextColumn get localSha1 => text().nullable()();

  IntColumn get localBytes => integer().nullable()();

  TextColumn get remoteSha1 => text().nullable()();

  IntColumn get remoteBytes => integer().nullable()();

  TextColumn get motionLocalSha1 => text().nullable()();

  IntColumn get motionLocalBytes => integer().nullable()();

  TextColumn get motionRemoteSha1 => text().nullable()();

  IntColumn get motionRemoteBytes => integer().nullable()();

  DateTimeColumn get firstL3At => customType(clampedDateTime).nullable()();

  IntColumn get sealedRevision => integer().nullable()();

  BoolColumn get sealedReadbackOk => boolean().withDefault(const Constant(false))();

  BoolColumn get albumAckOk => boolean().withDefault(const Constant(false))();

  BoolColumn get finalRecheckOk => boolean().withDefault(const Constant(false))();

  TextColumn get deleteResult => text().nullable()();

  TextColumn get blockReason => text().nullable()();

  @override
  Set<Column> get primaryKey => {operationId, batchId, localId};
}

class RemoteAssetArchiveSnapshotEntity extends Table with DriftDefaultsMixin {
  const RemoteAssetArchiveSnapshotEntity();

  TextColumn get assetId => text().references(RemoteAssetEntity, #id, onDelete: KeyAction.cascade)();

  TextColumn get key => text()();

  TextColumn get valueJson => text()();

  @override
  Set<Column> get primaryKey => {assetId, key};
}
