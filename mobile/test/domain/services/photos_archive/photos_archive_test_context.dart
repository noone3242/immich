import 'dart:async';

import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_coordinator.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_scope.service.dart';
import 'package:immich_mobile/domain/services/store.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/archive_original_reader.dart';
import 'package:immich_mobile/infrastructure/repositories/photos_archive.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/photos_archive_api.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';
import 'package:immich_mobile/platform/photos_archive_api.g.dart';
import 'package:mocktail/mocktail.dart';

import '../../../fixtures/user.stub.dart';
import '../../../medium/repository_context.dart';
import '../../utils/photos_archive_fixtures.dart';

const kArchiveEndpoint = 'https://nas.local/api';
const kArchiveExternalEndpoint = 'https://photos.example.com/api';

class MockPhotosArchiveApi extends Mock implements PhotosArchiveApi {}

class FakeArchiveServer implements PhotosArchiveApiRepository {
  final Map<String, ArchiveRemoteAsset> assets = {};
  final Map<String, Map<String, Object?>> metadata = {};
  final Map<String, ArchiveRemoteAlbum> albums = {};
  final Map<String, Set<String>> albumAssets = {};
  final Set<String> failAlbumAdds = {};
  final List<String> calls = [];
  FutureOr<void> Function(String call)? beforeCall;
  Map<String, Object?>? Function(String assetId, String key, Map<String, Object?>? stored)? readbackOverride;
  void Function(String assetId)? afterSetFavorite;
  int _albumCounter = 0;

  Future<void> _log(String call) async {
    await beforeCall?.call(call);
    calls.add(call);
  }

  void addAsset({
    required String id,
    required String checksum,
    String ownerId = 'admin',
    bool isTrashed = false,
    bool isOffline = false,
    bool isLocked = false,
    bool isFavorite = false,
    String? livePhotoVideoId,
  }) {
    assets[id] = ArchiveRemoteAsset(
      id: id,
      checksum: checksum,
      ownerId: ownerId,
      isTrashed: isTrashed,
      isOffline: isOffline,
      isLocked: isLocked,
      isFavorite: isFavorite,
      livePhotoVideoId: livePhotoVideoId,
    );
  }

  ArchiveRemoteAsset _copy(ArchiveRemoteAsset asset, {bool? isFavorite, String? livePhotoVideoId, bool? isTrashed}) =>
      ArchiveRemoteAsset(
        id: asset.id,
        checksum: asset.checksum,
        ownerId: asset.ownerId,
        isTrashed: isTrashed ?? asset.isTrashed,
        isOffline: asset.isOffline,
        isLocked: asset.isLocked,
        isFavorite: isFavorite ?? asset.isFavorite,
        livePhotoVideoId: livePhotoVideoId ?? asset.livePhotoVideoId,
      );

  void trash(String id) => assets[id] = _copy(assets[id]!, isTrashed: true);

  void unfavorite(String id) => assets[id] = _copy(assets[id]!, isFavorite: false);

  @override
  Future<ArchiveRemoteAsset?> getAsset(String id) async {
    await _log('getAsset:$id');
    return assets[id];
  }

  @override
  Future<void> putMetadata(String assetId, String key, Map<String, Object?> value) async {
    await _log('putMetadata:$assetId:$key');
    metadata['$assetId|$key'] = Map.of(value);
  }

  @override
  Future<Map<String, Object?>?> getMetadata(String assetId, String key) async {
    await _log('getMetadata:$assetId:$key');
    final stored = metadata['$assetId|$key'];
    final override = readbackOverride;
    return override == null ? stored : override(assetId, key, stored);
  }

  @override
  Future<void> setFavorite(String assetId) async {
    await _log('setFavorite:$assetId');
    assets[assetId] = _copy(assets[assetId]!, isFavorite: true);
    afterSetFavorite?.call(assetId);
  }

  @override
  Future<void> setLivePhotoVideoId(String stillId, String videoId) async {
    await _log('setLivePhotoVideoId:$stillId:$videoId');
    assets[stillId] = _copy(assets[stillId]!, livePhotoVideoId: videoId);
  }

  @override
  Future<ArchiveRemoteAlbum?> getAlbum(String id) async {
    await _log('getAlbum:$id');
    return albums[id];
  }

  @override
  Future<ArchiveRemoteAlbum> createAlbum(String name) async {
    await _log('createAlbum:$name');
    final album = ArchiveRemoteAlbum(id: 'remote-album-${++_albumCounter}', name: name, ownerId: 'admin');
    albums[album.id] = album;
    return album;
  }

  @override
  Future<void> renameAlbum(String id, String name) async {
    await _log('renameAlbum:$id:$name');
    albums[id] = ArchiveRemoteAlbum(id: id, name: name, ownerId: albums[id]!.ownerId);
  }

  @override
  Future<Map<String, ArchiveAlbumAddStatus>> addAssetsToAlbum(String albumId, List<String> assetIds) async {
    await _log('addAssets:$albumId:${assetIds.join(',')}');
    final members = albumAssets.putIfAbsent(albumId, () => {});
    return {
      for (final id in assetIds)
        id: failAlbumAdds.contains(id)
            ? ArchiveAlbumAddStatus.failed
            : members.add(id)
            ? ArchiveAlbumAddStatus.added
            : ArchiveAlbumAddStatus.duplicate,
    };
  }
}

class FakeOriginalReader implements ArchiveOriginalReader {
  final Map<String, ArchiveDigest> originals = {};
  final List<String> calls = [];
  FutureOr<void> Function(String assetId)? beforeRead;
  ArchiveRemoteReadException? error;

  @override
  Uri originalUri(ArchiveScope scope, String assetId) =>
      Uri.parse('${scope.endpoint}/assets/$assetId/original?edited=false');

  @override
  Future<ArchiveDigest> digest(
    ArchiveScope scope,
    String assetId, {
    required Completer<void> cancellation,
    ArchiveReadProgress? onProgress,
  }) async {
    await beforeRead?.call(assetId);
    calls.add('read:$assetId');
    if (error != null) {
      throw error!;
    }
    final digest = originals[assetId];
    if (digest == null) {
      throw const ArchiveRemoteReadException('missing');
    }
    onProgress?.call(digest.byteCount, digest.byteCount, 1);
    return digest;
  }
}

class ArchiveTestContext {
  final MediumRepositoryContext medium;
  final PhotosArchiveRepository repository;
  final PhotosArchiveScopeService scopeService;
  final MockPhotosArchiveApi native = MockPhotosArchiveApi();
  final FakeArchiveServer server = FakeArchiveServer();
  final FakeOriginalReader reader = FakeOriginalReader();
  final Map<String, PlatformResourceManifest> manifests = {};
  final Map<String, PlatformResourceHash> hashes = {};
  final List<String> nativeCalls = [];
  final List<String> externalAliases = [kArchiveExternalEndpoint];
  final PhotosArchiveCoordinator coordinator = PhotosArchiveCoordinator();
  String authorization = 'authorized';
  PlatformArchiveDeleteResult Function(List<String> ids)? onDelete;
  void Function()? beforeDelete;

  ArchiveTestContext._(this.medium, this.repository, this.scopeService);

  static MediumRepositoryContext? _storeContext;

  static Future<ArchiveTestContext> create() async {
    final storeContext = _storeContext ??= MediumRepositoryContext();
    await StoreService.init(storeRepository: StoreRepository(storeContext.db), listenUpdates: false);
    await Store.clear();
    final medium = MediumRepositoryContext();
    final repository = PhotosArchiveRepository(medium.db);
    late final ArchiveTestContext context;
    final scopeService = PhotosArchiveScopeService(repository, () => context.externalAliases);
    context = ArchiveTestContext._(medium, repository, scopeService);
    await medium.newUser(id: UserStub.admin.id);
    await medium.newAuthUser(id: UserStub.admin.id);
    await Store.put(StoreKey.currentUser, UserStub.admin);
    await Store.put(StoreKey.serverUrl, 'https://NAS.local/');
    await Store.put(StoreKey.serverEndpoint, kArchiveEndpoint);
    await Store.put(StoreKey.deviceId, 'device-1');
    await Store.put(StoreKey.photosArchiveEnabled, true);
    context._stubNative();
    return context;
  }

  void _stubNative() {
    when(() => native.getAuthorizationStatus()).thenAnswer((_) async {
      nativeCalls.add('getAuthorizationStatus');
      return authorization;
    });
    when(() => native.getResourceManifests(any())).thenAnswer((invocation) async {
      final ids = (invocation.positionalArguments.first as List).cast<String>();
      nativeCalls.add('getResourceManifests:${ids.join(',')}');
      return [
        for (final id in ids)
          manifests[id] ?? archiveManifest(const [], assetId: id, found: false, authorization: authorization),
      ];
    });
    when(() => native.hashResource(any(), any(), any())).thenAnswer((invocation) async {
      final id = invocation.positionalArguments[0] as String;
      final kind = invocation.positionalArguments[1] as String;
      nativeCalls.add('hashResource:$id:$kind');
      return hashes['$id|$kind'] ??
          PlatformResourceHash(assetId: id, kind: kind, byteCount: 0, errorCode: 'RESOURCE_NOT_FOUND');
    });
    when(() => native.cancelHash()).thenAnswer((_) async => nativeCalls.add('cancelHash'));
    when(() => native.deleteAssets(any(), any())).thenAnswer((invocation) async {
      final ids = (invocation.positionalArguments.first as List).cast<String>();
      final expected = (invocation.positionalArguments[1] as Map).cast<String, int>();
      beforeDelete?.call();
      nativeCalls.add('deleteAssets:${ids.join(',')}');
      final handler = onDelete;
      if (handler != null) {
        return handler(ids);
      }
      final changed = [
        for (final id in ids)
          if (manifests[id] != null && (manifests[id]!.modificationDateMs ?? -1) != expected[id]) id,
      ];
      final present = [
        for (final id in ids)
          if (manifests[id] != null && !changed.contains(id)) id,
      ];
      for (final id in present) {
        manifests.remove(id);
      }
      return PlatformArchiveDeleteResult(
        requested: ids,
        changedBefore: changed,
        presentBefore: present,
        success: true,
        absentAfter: present,
        authBefore: authorization,
        authAfter: authorization,
      );
    });
  }

  void setLocalHash(String localId, String kind, String sha1, int bytes) =>
      hashes['$localId|$kind'] = PlatformResourceHash(assetId: localId, kind: kind, sha1: sha1, byteCount: bytes);

  Future<void> dispose() async {
    await medium.dispose();
  }
}
