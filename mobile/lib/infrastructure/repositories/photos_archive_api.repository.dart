import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
// ignore: import_rule_openapi
import 'package:openapi/api.dart';

typedef ArchiveApiFactory = Future<PhotosArchiveApiRepository> Function(ArchiveScope scope);

class PhotosArchiveApiRepository {
  final AssetsApi _assetsApi;
  final AlbumsApi _albumsApi;

  const PhotosArchiveApiRepository(this._assetsApi, this._albumsApi);

  factory PhotosArchiveApiRepository.forScope(ArchiveScope scope, http.Client client) {
    if (!scope.endpointAliases.contains(scope.endpoint)) {
      throw ArchiveScopeChangedException('endpoint ${scope.endpoint} is not an alias of profile ${scope.profileId}');
    }
    final apiClient = ApiClient(basePath: scope.endpoint)..client = client;
    return PhotosArchiveApiRepository(AssetsApi(apiClient), AlbumsApi(apiClient));
  }

  Future<T> _call<T>(Future<T> Function() request) async {
    try {
      return await request();
    } on ApiException catch (error) {
      throw ArchiveApiException(error.message ?? 'api error', statusCode: error.code == 0 ? null : error.code);
    } on TimeoutException catch (error) {
      throw ArchiveApiException(error.toString());
    } on ArchiveApiException {
      rethrow;
    } catch (error) {
      throw ArchiveApiException(error.toString());
    }
  }

  Future<ArchiveRemoteAsset?> getAsset(String id) async {
    try {
      final dto = await _call(() => _assetsApi.getAssetInfo(id));
      if (dto == null) {
        return null;
      }
      return ArchiveRemoteAsset(
        id: dto.id,
        checksum: dto.checksum,
        ownerId: dto.ownerId,
        isTrashed: dto.isTrashed,
        isOffline: dto.isOffline,
        isLocked: dto.visibility == AssetVisibility.locked,
        isFavorite: dto.isFavorite,
        livePhotoVideoId: dto.livePhotoVideoId.orElse(null),
      );
    } on ArchiveApiException catch (error) {
      if (error.statusCode == 404 || error.statusCode == 400) {
        return null;
      }
      rethrow;
    }
  }

  Future<void> putMetadata(String assetId, String key, Map<String, Object?> value) => _call(
    () => _assetsApi.updateAssetMetadata(
      assetId,
      AssetMetadataUpsertDto(
        items: [AssetMetadataUpsertItemDto(key: key, value: Map<String, Object>.from(value))],
      ),
    ),
  );

  Future<Map<String, Object?>?> getMetadata(String assetId, String key) async {
    try {
      final dto = await _call(() => _assetsApi.getAssetMetadataByKey(assetId, key));
      return dto?.value;
    } on ArchiveApiException catch (error) {
      if (error.statusCode == 404) {
        return null;
      }
      rethrow;
    }
  }

  Future<void> setFavorite(String assetId) =>
      _call(() => _assetsApi.updateAsset(assetId, UpdateAssetDto(isFavorite: const Optional.present(true))));

  Future<void> setLivePhotoVideoId(String stillId, String videoId) =>
      _call(() => _assetsApi.updateAsset(stillId, UpdateAssetDto(livePhotoVideoId: Optional.present(videoId))));

  ArchiveRemoteAlbum _toAlbum(AlbumResponseDto dto) {
    final owner = dto.albumUsers.where((user) => user.role == AlbumUserRole.owner).firstOrNull;
    return ArchiveRemoteAlbum(id: dto.id, name: dto.albumName, ownerId: owner?.user.id ?? '');
  }

  Future<ArchiveRemoteAlbum?> getAlbum(String id) async {
    try {
      final dto = await _call(() => _albumsApi.getAlbumInfo(id));
      return dto == null ? null : _toAlbum(dto);
    } on ArchiveApiException catch (error) {
      if (error.statusCode == 404 || error.statusCode == 400) {
        return null;
      }
      rethrow;
    }
  }

  Future<ArchiveRemoteAlbum> createAlbum(String name) async {
    final dto = await _call(() => _albumsApi.createAlbum(CreateAlbumDto(albumName: name)));
    if (dto == null) {
      throw const ArchiveApiException('createAlbum returned no album');
    }
    return _toAlbum(dto);
  }

  Future<void> renameAlbum(String id, String name) =>
      _call(() => _albumsApi.updateAlbumInfo(id, UpdateAlbumDto(albumName: Optional.present(name))));

  Future<Map<String, ArchiveAlbumAddStatus>> addAssetsToAlbum(String albumId, List<String> assetIds) async {
    final results = await _call(() => _albumsApi.addAssetsToAlbum(albumId, BulkIdsDto(ids: assetIds)));
    final statuses = {for (final id in assetIds) id: ArchiveAlbumAddStatus.failed};
    for (final result in results ?? const <BulkIdResponseDto>[]) {
      if (!statuses.containsKey(result.id)) {
        continue;
      }
      if (result.success) {
        statuses[result.id] = ArchiveAlbumAddStatus.added;
      } else if (result.error.orElse(null) == BulkIdErrorReason.duplicate) {
        statuses[result.id] = ArchiveAlbumAddStatus.duplicate;
      }
    }
    return statuses;
  }
}
