import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/domain/utils/photos_archive.utils.dart';
import 'package:immich_mobile/infrastructure/repositories/sync_stream.repository.dart';
import 'package:immich_mobile/providers/infrastructure/photos_archive.provider.dart';
import 'package:mocktail/mocktail.dart';
import 'package:openapi/api.dart';

import 'photos_archive_test_context.dart';

void main() {
  late ArchiveTestContext ctx;
  late ProviderContainer container;

  setUp(() async {
    ctx = await ArchiveTestContext.create();
    container = ProviderContainer(
      overrides: [
        photosArchiveRepositoryProvider.overrideWithValue(ctx.repository),
        photosArchiveAvailableProvider.overrideWithValue(true),
      ],
    );
  });

  tearDown(() async {
    container.dispose();
    await ctx.dispose();
  });

  test('a remote-only asset still shows every source snapshot after the local copies are gone', () async {
    final scope = (await ctx.scopeService.resolve(authorization: 'authorized'))!;
    await ctx.medium.newRemoteAsset(id: 'remote-a', checksum: 'sha-a', ownerId: 'admin');
    final keyA = archiveSourceAssetKey(scope.sourceScopeId, 'local-a');
    final keyB = archiveSourceAssetKey(scope.sourceScopeId, 'local-b');
    await SyncStreamRepository(ctx.medium.db).updateAssetsMetadataV1([
      SyncAssetMetadataV1(
        assetId: 'remote-a',
        key: archiveMetadataKey(keyA),
        value: {
          'state': 'sealed',
          'photosFavorite': true,
          'source': {'localId': 'local-a'},
          'albums': [
            {'albumLocalId': 'trip', 'name': 'Trip'},
          ],
        },
      ),
      SyncAssetMetadataV1(
        assetId: 'remote-a',
        key: archiveMetadataKey(keyB),
        value: {
          'state': 'provisional',
          'photosFavorite': false,
          'source': {'localId': 'local-b'},
          'albums': [],
        },
      ),
    ]);
    await ctx.repository.upsertAsset(
      ArchiveAssetRecord(
        sourceScopeId: scope.sourceScopeId,
        localId: 'local-a',
        serverProfileId: scope.profileId,
        sourceAssetKey: keyA,
        remoteId: 'remote-a',
        classification: ArchiveClassification.photo,
        deletionState: ArchiveDeletionState.deleted,
      ),
    );

    final sources = await container.read(
      photosArchiveAssetSnapshotsProvider((localId: null, remoteId: 'remote-a')).future,
    );

    expect(sources, hasLength(2));
    final a = sources.firstWhere((source) => source.key == archiveMetadataKey(keyA));
    final b = sources.firstWhere((source) => source.key == archiveMetadataKey(keyB));
    expect(a.snapshot!['photosFavorite'], true);
    expect(((a.snapshot!['albums']! as List).single as Map)['name'], 'Trip');
    expect(a.record!.deletionState, ArchiveDeletionState.deleted);
    expect(b.snapshot!['photosFavorite'], false);
    expect(b.record, isNull);
    verifyNever(() => ctx.native.getResourceManifests(any()));
  });
}
