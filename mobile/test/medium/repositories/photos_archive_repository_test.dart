import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/domain/models/timeline.model.dart';
import 'package:immich_mobile/infrastructure/repositories/photos_archive.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/remote_album.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/sync_stream.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/timeline.repository.dart';
import 'package:openapi/api.dart';

import '../repository_context.dart';

void main() {
  late MediumRepositoryContext ctx;
  late PhotosArchiveRepository sut;
  late SyncStreamRepository syncStream;

  setUp(() async {
    ctx = MediumRepositoryContext();
    sut = PhotosArchiveRepository(ctx.db);
    syncStream = SyncStreamRepository(ctx.db);
    await ctx.newUser(id: 'admin');
  });

  tearDown(() async {
    await ctx.dispose();
  });

  group('archive snapshots from the sync stream', () {
    test('stores and deletes pa1 keys per asset without touching the mobile-app metadata', () async {
      await ctx.newRemoteAsset(id: 'remote-a', ownerId: 'admin');
      const keyA = 'pa1.aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      const keyB = 'pa1.bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

      await syncStream.updateAssetsMetadataV1([
        SyncAssetMetadataV1(assetId: 'remote-a', key: keyA, value: {'photosFavorite': true}),
        SyncAssetMetadataV1(assetId: 'remote-a', key: keyB, value: {'photosFavorite': false}),
        SyncAssetMetadataV1(assetId: 'remote-a', key: kMobileMetadataKey, value: {'iCloudId': 'cloud-1'}),
      ]);

      expect(await sut.getRemoteSnapshot('remote-a', keyA), {'photosFavorite': true});
      expect(await sut.getRemoteSnapshot('remote-a', keyB), {'photosFavorite': false});
      expect((await ctx.db.select(ctx.db.remoteAssetCloudIdEntity).getSingle()).cloudId, 'cloud-1');

      await syncStream.updateAssetsMetadataV1([
        SyncAssetMetadataV1(assetId: 'remote-a', key: keyA, value: {'photosFavorite': false}),
      ]);
      expect(await sut.getRemoteSnapshot('remote-a', keyA), {'photosFavorite': false});

      await syncStream.deleteAssetsMetadataV1([SyncAssetMetadataDeleteV1(assetId: 'remote-a', key: keyA)]);
      expect(await sut.getRemoteSnapshotKeys('remote-a'), [keyB]);
      expect(await ctx.db.select(ctx.db.remoteAssetCloudIdEntity).get(), hasLength(1));
    });

    test('ignores unrelated metadata keys', () async {
      await ctx.newRemoteAsset(id: 'remote-a', ownerId: 'admin');

      await syncStream.updateAssetsMetadataV1([
        SyncAssetMetadataV1(assetId: 'remote-a', key: 'other', value: {'x': 1}),
      ]);

      expect(await sut.getRemoteSnapshotKeys('remote-a'), isEmpty);
    });
  });

  group('uploaded assets', () {
    test('only lists device assets with a live remote copy owned by the user', () async {
      await ctx.newUser(id: 'partner');
      await ctx.newRemoteAsset(id: 'mine', checksum: 'sha-mine', ownerId: 'admin');
      await ctx.newRemoteAsset(id: 'partners', checksum: 'sha-partner', ownerId: 'partner');
      await ctx.newRemoteAsset(id: 'deleted', checksum: 'sha-deleted', ownerId: 'admin', deletedAt: DateTime(2025));
      await ctx.newLocalAsset(id: 'local-mine', checksum: 'sha-mine');
      await ctx.newLocalAsset(id: 'local-partner', checksum: 'sha-partner');
      await ctx.newLocalAsset(id: 'local-deleted', checksum: 'sha-deleted');

      final uploaded = await sut.getUploadedAssets('admin');

      expect(uploaded.map((a) => (a.localId, a.remoteId)), [('local-mine', 'mine')]);
    });
  });

  group('uploaded assets for one batch', () {
    test('only returns the requested local ids', () async {
      for (var i = 0; i < 5; i++) {
        await ctx.newRemoteAsset(id: 'remote-$i', checksum: 'sha-$i', ownerId: 'admin');
        await ctx.newLocalAsset(id: 'local-$i', checksum: 'sha-$i');
      }

      final batch = await sut.getUploadedAssets('admin', localIds: ['local-1', 'local-3', 'missing']);

      expect(batch.map((a) => a.localId).toSet(), {'local-1', 'local-3'});
    });
  });

  group('after a verified cleanup', () {
    test('the asset stays in favorites, its archive album and keeps its snapshot', () async {
      await ctx.newRemoteAsset(id: 'remote-a', checksum: 'sha-a', ownerId: 'admin', isFavorite: true);
      await ctx.newRemoteAlbum(id: 'album', ownerId: 'admin');
      await ctx.newRemoteAlbumAsset(albumId: 'album', assetId: 'remote-a');
      await ctx.newLocalAsset(id: 'local-a', checksum: 'sha-a');
      const key = 'pa1.aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      await syncStream.updateAssetsMetadataV1([
        SyncAssetMetadataV1(assetId: 'remote-a', key: key, value: {'state': 'sealed'}),
      ]);

      await sut.deleteLocalAssets(['local-a']);

      expect(await ctx.db.localAssetRepository.get('local-a'), isNull);
      final favorites = await TimelineRepository(ctx.db).favorite('admin', GroupAssetsBy.none).assetSource(0, 10);
      expect(favorites.map((a) => a.name), ['remote_remote-a.jpg']);
      final albumAssets = await RemoteAlbumRepository(ctx.db).getAssets('album');
      expect(albumAssets.map((a) => a.id), ['remote-a']);
      expect(jsonEncode(await sut.getRemoteSnapshot('remote-a', key)), jsonEncode({'state': 'sealed'}));
    });
  });
}
