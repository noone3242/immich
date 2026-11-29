import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:cupertino_http/cupertino_http.dart';
import 'package:flutter/widgets.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/domain/models/server_capability.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_cleanup.service.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_coordinator.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_queue.service.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_scope.service.dart';
import 'package:immich_mobile/domain/utils/photos_archive.utils.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/infrastructure/repositories/archive_original_reader.dart';
import 'package:immich_mobile/infrastructure/repositories/photos_archive.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/photos_archive_api.repository.dart';
import 'package:immich_mobile/platform/photos_archive_api.g.dart';
import 'package:immich_mobile/providers/background_sync.provider.dart';
import 'package:immich_mobile/providers/infrastructure/db.provider.dart';
import 'package:immich_mobile/providers/infrastructure/storage.provider.dart';
import 'package:immich_mobile/providers/server_info.provider.dart';
import 'package:immich_mobile/repositories/upload.repository.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;

final photosArchiveNativeApiProvider = Provider<PhotosArchiveApi>((ref) => PhotosArchiveApi());

final photosArchiveRepositoryProvider = Provider<PhotosArchiveRepository>(
  (ref) => PhotosArchiveRepository(ref.watch(driftProvider)),
);

final photosArchiveScopeServiceProvider = Provider<PhotosArchiveScopeService>(
  (ref) => PhotosArchiveScopeService(ref.watch(photosArchiveRepositoryProvider), ApiService.getServerUrls),
);

final photosArchiveCoordinatorProvider = Provider<PhotosArchiveCoordinator>((ref) => PhotosArchiveCoordinator());

final photosArchiveAvailableProvider = Provider<bool>((ref) => CurrentPlatform.isIOS);

class PhotosArchiveHttpClients {
  final PhotosArchiveApi _nativeApi;
  int? _generation;
  http.Client? _client;

  PhotosArchiveHttpClients(this._nativeApi);

  Future<http.Client> uncachedClient() async {
    final generation = Store.get(StoreKey.photosArchiveScopeGeneration, 0);
    final existing = _client;
    if (existing != null && _generation == generation) {
      return existing;
    }
    existing?.close();
    final pointer = Pointer<Void>.fromAddress(await _nativeApi.createUncachedSession());
    final client = CupertinoClient.fromSharedSession(URLSession.fromRawPointer(pointer.cast()));
    _client = client;
    _generation = generation;
    return client;
  }
}

final photosArchiveHttpClientsProvider = Provider<PhotosArchiveHttpClients>(
  (ref) => PhotosArchiveHttpClients(ref.watch(photosArchiveNativeApiProvider)),
);

Future<bool> _serverSupportsArchive(Ref ref) async {
  final serverInfo = await ref.read(serverInfoProvider.notifier).getServerInfo();
  return serverInfo.serverVersion.supports(ServerCapability.cloudIdMetadata);
}

Future<PhotosArchiveApiRepository> _archiveApi(Ref ref, ArchiveScope scope) async =>
    PhotosArchiveApiRepository.forScope(scope, await ref.read(photosArchiveHttpClientsProvider).uncachedClient());

Future<String?> _uploadMotion(Ref ref, ArchiveScope scope, ArchiveTaskGuard guard, String localId) async {
  final localAsset = await ref.read(driftProvider).localAssetRepository.get(localId);
  if (localAsset == null) {
    return null;
  }
  final storage = ref.read(storageRepositoryProvider);
  final allowICloud = Store.get(StoreKey.photosArchiveAllowICloudDownload, false);
  final file =
      await storage.getMotionFileForAsset(localAsset) ??
      (allowICloud ? await storage.loadMotionFileFromCloud(localId) : null);
  if (file == null) {
    return null;
  }
  try {
    guard.check();
    if (Store.tryGet(StoreKey.serverEndpoint) != scope.endpoint) {
      throw const ArchiveScopeChangedException('upload endpoint differs from the bound endpoint');
    }
    final client = await ref.read(photosArchiveHttpClientsProvider).uncachedClient();
    final result = await ref
        .read(uploadRepositoryProvider)
        .uploadFile(
          file: file,
          originalFileName: p.setExtension(localAsset.name, p.extension(file.path)),
          fields: {
            'deviceAssetId': localId,
            'deviceId': scope.deviceId,
            'fileCreatedAt': localAsset.createdAt.toUtc().toIso8601String(),
            'fileModifiedAt': localAsset.updatedAt.toUtc().toIso8601String(),
            'isFavorite': 'false',
            'duration': (localAsset.durationMs ?? 0).toString(),
            'visibility': 'hidden',
          },
          cancelToken: guard.cancellation,
          logContext: 'archiveMotion[$localId]',
          httpClient: client,
        );
    return result.isSuccess ? result.remoteAssetId : null;
  } finally {
    if (Platform.isIOS) {
      await file.delete().catchError((_) => file);
    }
  }
}

Future<bool> _syncBeforeCleanup(Ref ref) async {
  final manager = ref.read(backgroundSyncProvider);
  try {
    await manager.syncLocal(full: true);
    return await manager.syncRemote();
  } catch (_) {
    return false;
  }
}

final photosArchiveAppVersionProvider = FutureProvider<String>((ref) async {
  final info = await PackageInfo.fromPlatform();
  return '${info.version}+${info.buildNumber}';
});

final photosArchiveQueueServiceProvider = FutureProvider<PhotosArchiveQueueService>((ref) async {
  return PhotosArchiveQueueService(
    coordinator: ref.watch(photosArchiveCoordinatorProvider),
    scopeService: ref.watch(photosArchiveScopeServiceProvider),
    repository: ref.watch(photosArchiveRepositoryProvider),
    nativeApi: ref.watch(photosArchiveNativeApiProvider),
    apiFactory: (scope) => _archiveApi(ref, scope),
    motionUploader: (scope, guard, localId) => _uploadMotion(ref, scope, guard, localId),
    isForeground: () => WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
    serverSupportsArchive: () => _serverSupportsArchive(ref),
    appVersion: await ref.watch(photosArchiveAppVersionProvider.future),
  );
});

final photosArchiveCleanupServiceProvider = FutureProvider<PhotosArchiveCleanupService>((ref) async {
  final db = ref.watch(driftProvider);
  final service = PhotosArchiveCleanupService(
    coordinator: ref.watch(photosArchiveCoordinatorProvider),
    scopeService: ref.watch(photosArchiveScopeServiceProvider),
    repository: ref.watch(photosArchiveRepositoryProvider),
    nativeApi: ref.watch(photosArchiveNativeApiProvider),
    apiFactory: (scope) => _archiveApi(ref, scope),
    readerFactory: (scope) async =>
        ArchiveOriginalReader(await ref.read(photosArchiveHttpClientsProvider).uncachedClient()),
    l1Candidates: (userId, filter) async {
      final result = await db.localAssetRepository.getRemovalCandidates(
        userId,
        filter.cutoff,
        keepMediaType: filter.keepMediaType,
        keepFavorites: filter.keepFavorites,
        keepAlbumIds: filter.keepAlbumIds,
      );
      return result.assets.map((asset) => asset.id).toList();
    },
    syncBeforeCleanup: () => _syncBeforeCleanup(ref),
    serverSupportsArchive: () => _serverSupportsArchive(ref),
    appVersion: await ref.watch(photosArchiveAppVersionProvider.future),
  );
  ref.onDispose(() => unawaited(service.cancel()));
  return service;
});

class PhotosArchiveStatus {
  final bool enabled;
  final bool serverSupported;
  final String authorization;
  final ArchiveScope? scope;
  final Map<ArchiveClassification, int> classifications;
  final Map<ArchiveBlockReason, int> blockReasons;
  final int tracked;
  final int synced;
  final int archivePicks;
  final int deleted;
  final int localFavorites;
  final List<String> recentErrors;

  const PhotosArchiveStatus({
    required this.enabled,
    required this.serverSupported,
    required this.authorization,
    this.scope,
    this.classifications = const {},
    this.blockReasons = const {},
    this.tracked = 0,
    this.synced = 0,
    this.archivePicks = 0,
    this.deleted = 0,
    this.localFavorites = 0,
    this.recentErrors = const [],
  });
}

final photosArchiveStatusProvider = FutureProvider.autoDispose<PhotosArchiveStatus>((ref) async {
  final scopeService = ref.watch(photosArchiveScopeServiceProvider);
  final repository = ref.watch(photosArchiveRepositoryProvider);
  final authorization = await ref.watch(photosArchiveNativeApiProvider).getAuthorizationStatus();
  final serverSupported = await _serverSupportsArchive(ref).catchError((_) => false);
  final localFavorites = await repository.countLocalFavorites();
  if (!scopeService.isEnabled) {
    return PhotosArchiveStatus(
      enabled: false,
      serverSupported: serverSupported,
      authorization: authorization,
      localFavorites: localFavorites,
    );
  }
  final scope = await scopeService.resolve(authorization: authorization);
  final records = scope == null
      ? const <ArchiveAssetRecord>[]
      : await repository.getAssetsForScope(scope.sourceScopeId);
  final classifications = <ArchiveClassification, int>{};
  final blockReasons = <ArchiveBlockReason, int>{};
  for (final record in records.where((r) => r.deletionState != ArchiveDeletionState.deleted)) {
    if (record.classification case final classification?) {
      classifications[classification] = (classifications[classification] ?? 0) + 1;
    }
    if (record.blockReason case final reason?) {
      blockReasons[reason] = (blockReasons[reason] ?? 0) + 1;
    }
  }
  return PhotosArchiveStatus(
    enabled: true,
    serverSupported: serverSupported,
    authorization: authorization,
    scope: scope,
    classifications: classifications,
    blockReasons: blockReasons,
    tracked: records.length,
    synced: records.where((r) => r.provisionalSynced).length,
    archivePicks: records.where((r) => r.archiveSelected).length,
    deleted: records.where((r) => r.deletionState == ArchiveDeletionState.deleted).length,
    localFavorites: localFavorites,
    recentErrors: records.map((r) => r.lastError).nonNulls.take(5).toList(),
  );
});

final photosArchiveLocalAlbumsProvider = FutureProvider.autoDispose<List<ArchiveLocalAlbum>>(
  (ref) => ref.watch(photosArchiveRepositoryProvider).getLocalAlbums(),
);

class PhotosArchiveAlbumOption {
  final ArchiveLocalAlbum album;
  final ArchiveAlbumRecord? record;

  const PhotosArchiveAlbumOption(this.album, this.record);

  bool get selected => record?.selected ?? false;
}

final photosArchiveAlbumOptionsProvider = FutureProvider.autoDispose<List<PhotosArchiveAlbumOption>>((ref) async {
  final repository = ref.watch(photosArchiveRepositoryProvider);
  final authorization = await ref.watch(photosArchiveNativeApiProvider).getAuthorizationStatus();
  final scope = await ref.watch(photosArchiveScopeServiceProvider).resolve(authorization: authorization);
  final records = scope == null
      ? const <String, ArchiveAlbumRecord>{}
      : {for (final record in await repository.getAlbums(scope.sourceScopeId)) record.albumLocalId: record};
  final albums = await repository.getLocalAlbums();
  return [
    for (final album in albums.where((a) => !a.isIosSharedAlbum)) PhotosArchiveAlbumOption(album, records[album.id]),
  ];
});

class PhotosArchiveSourceSnapshot {
  final String key;
  final Map<String, Object?>? snapshot;
  final ArchiveAssetRecord? record;

  const PhotosArchiveSourceSnapshot({required this.key, this.snapshot, this.record});
}

final photosArchiveAssetSnapshotsProvider = FutureProvider.autoDispose
    .family<List<PhotosArchiveSourceSnapshot>, ({String? localId, String? remoteId})>((ref, asset) async {
      if (!ref.watch(photosArchiveAvailableProvider)) {
        return const [];
      }
      final repository = ref.watch(photosArchiveRepositoryProvider);
      final profileId = Store.tryGet(StoreKey.photosArchiveActiveProfileId);
      final records = <ArchiveAssetRecord>[
        if (profileId != null && asset.localId != null)
          ...await repository.getAssetsByLocalId(profileId, asset.localId!),
      ];
      final remoteId = asset.remoteId ?? records.map((record) => record.remoteId).nonNulls.firstOrNull;
      if (profileId != null && remoteId != null) {
        for (final record in await repository.getAssetsByRemoteId(profileId, remoteId)) {
          if (!records.any((known) => known.sourceAssetKey == record.sourceAssetKey)) {
            records.add(record);
          }
        }
      }
      final snapshots = remoteId == null
          ? const <String, Map<String, Object?>>{}
          : await repository.getRemoteSnapshots(remoteId);
      final entries = <PhotosArchiveSourceSnapshot>[
        for (final entry in snapshots.entries)
          if (entry.key.startsWith(kArchiveMetadataKeyPrefix))
            PhotosArchiveSourceSnapshot(
              key: entry.key,
              snapshot: entry.value,
              record: records.where((record) => archiveMetadataKey(record.sourceAssetKey) == entry.key).firstOrNull,
            ),
      ];
      for (final record in records) {
        final key = archiveMetadataKey(record.sourceAssetKey);
        if (!entries.any((entry) => entry.key == key)) {
          entries.add(PhotosArchiveSourceSnapshot(key: key, record: record));
        }
      }
      return entries;
    });
