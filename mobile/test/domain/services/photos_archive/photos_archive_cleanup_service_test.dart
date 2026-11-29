import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_cleanup.service.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_scope.service.dart';
import 'package:immich_mobile/domain/utils/photos_archive.utils.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/photos_archive.repository.dart';
import 'package:immich_mobile/platform/photos_archive_api.g.dart';
import 'package:mocktail/mocktail.dart';

import '../../utils/photos_archive_fixtures.dart';
import 'photos_archive_test_context.dart';

void main() {
  late ArchiveTestContext ctx;
  late PhotosArchiveCleanupService sut;
  late DateTime now;
  late bool syncSucceeds;
  late List<String> l1;
  late List<String> calls;

  setUp(() async {
    ctx = await ArchiveTestContext.create();
    now = DateTime.utc(2025, 6, 1, 12);
    syncSucceeds = true;
    l1 = [];
    calls = [];
    sut = PhotosArchiveCleanupService(
      coordinator: ctx.coordinator,
      scopeService: ctx.scopeService,
      repository: ctx.repository,
      nativeApi: ctx.native,
      apiFactory: (scope) async => ctx.server,
      readerFactory: (scope) async => ctx.reader,
      l1Candidates: (userId, filter) async => l1,
      syncBeforeCleanup: () async => syncSucceeds,
      serverSupportsArchive: () async => true,
      appVersion: 'test',
      now: () => now,
    );
    ctx.server.beforeCall = (call) => calls.add('server:${call.split(':').first}');
    ctx.reader.beforeRead = (id) => calls.add('read:$id');
  });

  tearDown(() async {
    await ctx.dispose();
  });

  Future<ArchiveScope> scope() async => (await ctx.scopeService.resolve(authorization: 'authorized'))!;

  Future<void> seedPhoto(
    String localId, {
    List<PlatformArchiveAlbum> albums = const [],
    bool favorite = false,
    bool favoriteLastSeen = false,
    bool remoteFavorite = false,
    String? cloudId,
  }) async {
    final remoteId = 'remote-$localId';
    final sha = 'sha-$localId';
    await ctx.medium.newLocalAsset(id: localId, checksum: sha, iCloudId: cloudId);
    await ctx.medium.newRemoteAsset(id: remoteId, checksum: sha, ownerId: 'admin');
    ctx.server.addAsset(id: remoteId, checksum: sha, isFavorite: remoteFavorite);
    ctx.manifests[localId] = archiveManifest(['photo'], assetId: localId, albums: albums, favorite: favorite);
    ctx.setLocalHash(localId, 'photo', sha, 1000);
    ctx.reader.originals[remoteId] = ArchiveDigest(sha1: sha, byteCount: 1000);
    final s = await scope();
    await ctx.repository.upsertAsset(
      ArchiveAssetRecord(
        sourceScopeId: s.sourceScopeId,
        localId: localId,
        serverProfileId: s.profileId,
        sourceAssetKey: archiveSourceAssetKey(s.sourceScopeId, localId),
        remoteId: remoteId,
        classification: ArchiveClassification.photo,
        photosFavoriteLastSeen: favoriteLastSeen,
        archiveSelected: favoriteLastSeen,
      ),
    );
    l1.add(localId);
  }

  Future<void> seedLive(String localId) async {
    await seedPhoto(localId);
    ctx.manifests[localId] = archiveManifest(['photo', 'pairedVideo'], assetId: localId);
    ctx.server.addAsset(id: 'motion-$localId', checksum: 'sha-motion-$localId');
    ctx.server.addAsset(id: 'remote-$localId', checksum: 'sha-$localId', livePhotoVideoId: 'motion-$localId');
    ctx.setLocalHash(localId, 'pairedVideo', 'sha-motion-$localId', 3000);
    ctx.reader.originals['motion-$localId'] = ArchiveDigest(sha1: 'sha-motion-$localId', byteCount: 3000);
  }

  Future<ArchiveCleanupOutcome> runAll() async {
    final preview = await sut.preview(ArchiveCleanupFilter(cutoff: now));
    final operation = await sut.start(
      localIds: preview.estimatedEligible,
      confirmedCount: preview.estimatedEligible.length,
    );
    return sut.run(operation);
  }

  List<String> deleteCalls() => ctx.nativeCalls.where((c) => c.startsWith('deleteAssets')).toList();

  group('happy path', () {
    test('verifies, seals, confirms and only then deletes the local copy', () async {
      await seedPhoto('a');
      ctx.beforeDelete = () => calls.add('native:delete');

      final outcome = await runAll();

      expect(outcome.deleted, ['a']);
      expect(deleteCalls(), ['deleteAssets:a']);
      final firstRead = calls.indexOf('read:remote-a');
      final put = calls.indexOf('server:putMetadata');
      final readback = calls.indexOf('server:getMetadata');
      final delete = calls.indexOf('native:delete');
      expect(firstRead, greaterThanOrEqualTo(0));
      expect(put, greaterThan(firstRead));
      expect(readback, greaterThan(put));
      expect(calls.lastIndexOf('server:getMetadata'), lessThan(delete));
      expect(calls.lastIndexOf('server:getAsset'), lessThan(delete));
    });

    test('the server holds the sealed snapshot with the verified digest before the delete', () async {
      await seedPhoto('a');
      Map<String, Object?>? snapshotAtDelete;
      final s = await scope();
      final key = archiveMetadataKey(archiveSourceAssetKey(s.sourceScopeId, 'a'));
      ctx.beforeDelete = () => snapshotAtDelete = ctx.server.metadata['remote-a|$key'];

      await runAll();

      expect(snapshotAtDelete, isNotNull);
      expect(snapshotAtDelete!['state'], 'sealed');
      final resource = (snapshotAtDelete!['resources']! as List).cast<Map>().single;
      expect(resource['sha1'], 'sha-a');
      expect(resource['byteCount'], 1000);
    });

    test('the local database row is removed and the archive record says deleted', () async {
      await seedPhoto('a');

      await runAll();

      final s = await scope();
      final record = await ctx.repository.getAsset(s.sourceScopeId, 'a');
      expect(record!.deletionState, ArchiveDeletionState.deleted);
      expect(record.localDeletedAt, now);
      expect(await ctx.medium.db.localAssetRepository.get('a'), isNull);
    });

    test('never calls any server delete or trash API', () async {
      await seedPhoto('a');
      await seedLive('b');

      await runAll();

      final allowed = {'getAsset', 'putMetadata', 'getMetadata', 'addAssets', 'getAlbum'};
      expect(ctx.server.calls.map((c) => c.split(':').first).toSet().difference(allowed), isEmpty);
    });

    test('a Live Photo is deleted only after its video is verified too', () async {
      await seedLive('b');

      final outcome = await runAll();

      expect(outcome.deleted, ['b']);
      expect(ctx.reader.calls, containsAll(['read:remote-b', 'read:motion-b']));
    });
  });

  group('review fixes', () {
    test('the iCloud id survives sealing and the local delete', () async {
      await seedPhoto('a', cloudId: 'cloud-a');
      final s = await scope();
      final key = archiveMetadataKey(archiveSourceAssetKey(s.sourceScopeId, 'a'));
      Map<String, Object?>? sealedAtDelete;
      ctx.beforeDelete = () => sealedAtDelete = ctx.server.metadata['remote-a|$key'];

      final outcome = await runAll();

      expect(outcome.deleted, ['a']);
      expect((sealedAtDelete!['source']! as Map)['cloudId'], 'cloud-a');
      expect((ctx.server.metadata['remote-a|$key']!['source']! as Map)['cloudId'], 'cloud-a');
    });

    test('joining a shared album after the preview blocks the delete', () async {
      await seedPhoto('a');
      final preview = await sut.preview(ArchiveCleanupFilter(cutoff: now));
      expect(preview.estimatedEligible, ['a']);
      ctx.manifests['a'] = archiveManifest(
        ['photo'],
        assetId: 'a',
        albums: [PlatformArchiveAlbum(id: 'shared', name: 'Family', kind: 'cloudShared', isShared: true)],
      );

      final operation = await sut.start(localIds: preview.estimatedEligible, confirmedCount: 1);
      final outcome = await sut.run(operation);

      expect(outcome.skipped['a'], ArchiveBlockReason.sharedOrNotInLibrary);
      expect(deleteCalls(), isEmpty);
    });

    test('a pending Photos favorite that the server rejects blocks the delete', () async {
      await seedPhoto('a', favorite: true);
      ctx.server.beforeCall = (call) {
        if (call.startsWith('setFavorite')) {
          throw const ArchiveApiException('server error', statusCode: 500);
        }
      };

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.favoriteNotSynced);
      expect(deleteCalls(), isEmpty);
    });

    test('a pending Photos favorite is applied, confirmed and sealed as an archive pick before the delete', () async {
      await seedPhoto('a', favorite: true);
      final s = await scope();
      final key = archiveMetadataKey(archiveSourceAssetKey(s.sourceScopeId, 'a'));
      Map<String, Object?>? sealedAtDelete;
      ctx.beforeDelete = () => sealedAtDelete = ctx.server.metadata['remote-a|$key'];

      final outcome = await runAll();

      final record = (await ctx.repository.getAsset(s.sourceScopeId, 'a'))!;
      expect(outcome.deleted, ['a']);
      expect(ctx.server.assets['remote-a']!.isFavorite, isTrue);
      expect(sealedAtDelete!['archiveSelected'], true);
      expect(record.archiveSelected, isTrue);
      expect(record.photosFavoriteLastSeen, isTrue);
    });

    test('a favorite request that does not stick on the server blocks the delete', () async {
      await seedPhoto('a', favorite: true);
      ctx.server.afterSetFavorite = (id) => ctx.server.unfavorite(id);

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.favoriteNotSynced);
      expect(deleteCalls(), isEmpty);
    });

    test('an Immich unfavorite of an already processed Photos favorite is not overwritten', () async {
      await seedPhoto('a', favorite: true, favoriteLastSeen: true);

      final outcome = await runAll();

      expect(outcome.deleted, ['a']);
      expect(ctx.server.calls.where((c) => c.startsWith('setFavorite')), isEmpty);
      expect(ctx.server.assets['remote-a']!.isFavorite, isFalse);
    });

    test('with favorite sync off a Photos favorite is not pushed', () async {
      await Store.put(StoreKey.photosArchiveSyncFavorites, false);
      await seedPhoto('a', favorite: true);

      final outcome = await runAll();

      expect(outcome.deleted, ['a']);
      expect(ctx.server.calls.where((c) => c.startsWith('setFavorite')), isEmpty);
    });

    test('a Photos change that lands during the last server readback blocks the delete', () async {
      await seedPhoto('a');
      var readbacks = 0;
      ctx.server.beforeCall = (call) {
        if (call.startsWith('getMetadata') && ++readbacks == 2) {
          ctx.manifests['a'] = archiveManifest(
            ['photo'],
            assetId: 'a',
            albums: [PlatformArchiveAlbum(id: 'new', name: 'New', kind: 'album', isShared: false)],
          );
        }
      };

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.photosChanged);
      expect(deleteCalls(), isEmpty);
    });

    test('an edit that the native delete sees at the request boundary is not deleted', () async {
      await seedPhoto('a');
      ctx.beforeDelete = () => ctx.manifests['a'] = archiveManifest(['photo'], assetId: 'a', modificationDateMs: 1);

      final outcome = await runAll();

      expect(outcome.deleted, isEmpty);
      expect(outcome.skipped['a'], ArchiveBlockReason.photosChanged);
      expect(ctx.manifests.containsKey('a'), isTrue);
    });

    test('a cleanup cannot start while another one holds the writer', () async {
      await seedPhoto('a');
      final preview = await sut.preview(ArchiveCleanupFilter(cutoff: now));
      await sut.start(localIds: preview.estimatedEligible, confirmedCount: 1);

      expect(() => sut.start(localIds: preview.estimatedEligible, confirmedCount: 1), throwsStateError);
      expect(ctx.coordinator.isCleanupActive, isTrue);

      await sut.cancel();
      expect(ctx.coordinator.isCleanupActive, isFalse);
    });

    test('a failed operation insert releases the writer so the next cleanup and reconcile can run', () async {
      await seedPhoto('a');
      final failing = _FailingOperationRepository(ctx.medium.db);
      final broken = PhotosArchiveCleanupService(
        coordinator: ctx.coordinator,
        scopeService: ctx.scopeService,
        repository: failing,
        nativeApi: ctx.native,
        apiFactory: (scope) async => ctx.server,
        readerFactory: (scope) async => ctx.reader,
        l1Candidates: (userId, filter) async => l1,
        syncBeforeCleanup: () async => true,
        serverSupportsArchive: () async => true,
        appVersion: 'test',
        now: () => now,
      );

      await expectLater(broken.start(localIds: ['a'], confirmedCount: 1), throwsA(isA<StateError>()));

      expect(ctx.coordinator.isCleanupActive, isFalse);
      expect(await ctx.coordinator.runReconcile(() async => 'ran', stop: () {}), 'ran');
      final outcome = await runAll();
      expect(outcome.deleted, ['a']);
    });

    test('a failing deferred reconcile does not hide a completed delete', () async {
      await seedPhoto('a');
      ctx.coordinator.registerReconcile(() async => throw const ArchiveApiException('server error', statusCode: 500));
      ctx.beforeDelete = () => unawaited(ctx.coordinator.runReconcile(() async => 'deferred', stop: () {}));

      final outcome = await runAll();
      await ctx.coordinator.deferredReconcile;

      expect(outcome.deleted, ['a']);
      expect(ctx.coordinator.isCleanupActive, isFalse);
      expect(await ctx.coordinator.runReconcile(() async => 'ran', stop: () {}), 'ran');
    });

    test('each batch reads only the uploaded rows of its own items', () async {
      for (var i = 0; i < 51; i++) {
        await seedPhoto('p$i');
      }
      final spy = _UploadedQuerySpy(ctx.medium.db);
      final spied = PhotosArchiveCleanupService(
        coordinator: ctx.coordinator,
        scopeService: ctx.scopeService,
        repository: spy,
        nativeApi: ctx.native,
        apiFactory: (scope) async => ctx.server,
        readerFactory: (scope) async => ctx.reader,
        l1Candidates: (userId, filter) async => l1,
        syncBeforeCleanup: () async => true,
        serverSupportsArchive: () async => true,
        appVersion: 'test',
        now: () => now,
      );

      final operation = await spied.start(localIds: [...l1], confirmedCount: l1.length);
      final outcome = await spied.run(operation);

      expect(outcome.deleted.length, 51);
      expect(spy.requests.map((ids) => ids?.length), [50, 1]);
    });

    test('cancelling while the native delete is running still records its result and stops later batches', () async {
      for (var i = 0; i < 51; i++) {
        await seedPhoto('p$i');
      }
      ctx.beforeDelete = () => unawaited(sut.cancel());

      final outcome = await runAll();

      expect(deleteCalls().length, 1);
      expect(outcome.deleted.length, 50);
      expect(outcome.skipped['p50'], ArchiveBlockReason.scopeChanged);
      final s = await scope();
      expect((await ctx.repository.getAsset(s.sourceScopeId, 'p0'))!.deletionState, ArchiveDeletionState.deleted);
    });
  });

  group('content verification', () {
    test('a stream that differs from the local bytes blocks the delete', () async {
      await seedPhoto('a');
      ctx.reader.originals['remote-a'] = const ArchiveDigest(sha1: 'other', byteCount: 1000);

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.remoteMismatch);
      expect(deleteCalls(), isEmpty);
    });

    test(
      'corrupted bytes on the server are caught even though the stored checksum and the last proof are fine',
      () async {
        await seedPhoto('a');
        final s = await scope();
        final record = (await ctx.repository.getAsset(s.sourceScopeId, 'a'))!;
        await ctx.repository.upsertAsset(
          ArchiveAssetRecord(
            sourceScopeId: record.sourceScopeId,
            localId: record.localId,
            serverProfileId: record.serverProfileId,
            sourceAssetKey: record.sourceAssetKey,
            remoteId: record.remoteId,
            lastL3At: now.subtract(const Duration(days: 1)),
            lastL3Result: 'sealed',
          ),
        );
        ctx.reader.originals['remote-a'] = const ArchiveDigest(sha1: 'corrupted', byteCount: 1000);

        final outcome = await runAll();

        expect(outcome.deleted, isEmpty);
        expect(deleteCalls(), isEmpty);
      },
    );

    test('a server checksum that differs from both streams blocks the delete', () async {
      await seedPhoto('a');
      ctx.server.addAsset(id: 'remote-a', checksum: 'stale');

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.remoteMismatch);
      expect(ctx.server.calls.where((c) => c.startsWith('putMetadata')), isEmpty);
      expect(deleteCalls(), isEmpty);
    });

    test('a byte count difference blocks the delete', () async {
      await seedPhoto('a');
      ctx.reader.originals['remote-a'] = const ArchiveDigest(sha1: 'sha-a', byteCount: 999);

      final outcome = await runAll();

      expect(outcome.deleted, isEmpty);
    });

    test('a Live Photo whose video differs is not deleted', () async {
      await seedLive('b');
      ctx.reader.originals['motion-b'] = const ArchiveDigest(sha1: 'other', byteCount: 3000);

      final outcome = await runAll();

      expect(outcome.skipped['b'], ArchiveBlockReason.remoteMismatch);
      expect(deleteCalls(), isEmpty);
    });

    test('a Live Photo without a linked video is not deleted', () async {
      await seedLive('b');
      ctx.server.addAsset(id: 'remote-b', checksum: 'sha-b');

      final outcome = await runAll();

      expect(outcome.skipped['b'], ArchiveBlockReason.livePhotoMotionMissing);
    });

    test('an unreadable original is a verification failure, not a delete', () async {
      await seedPhoto('a');
      ctx.reader.error = const ArchiveRemoteReadException('status 304 is not a complete 200 response');

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.verifyFailed);
      expect(deleteCalls(), isEmpty);
    });

    test('an iCloud-only item is skipped when iCloud downloads are off', () async {
      await seedPhoto('a');
      ctx.hashes['a|photo'] = PlatformResourceHash(assetId: 'a', kind: 'photo', byteCount: 0, errorCode: 'READ_FAILED');

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.iCloudOnlyNotAllowed);
      expect(ctx.reader.calls, isEmpty);
    });

    for (final (name, configure) in <(String, void Function(FakeArchiveServer))>[
      ('trashed', (server) => server.trash('remote-a')),
      ('offline', (server) => server.addAsset(id: 'remote-a', checksum: 'sha-a', isOffline: true)),
      ('locked', (server) => server.addAsset(id: 'remote-a', checksum: 'sha-a', isLocked: true)),
      ('owned by someone else', (server) => server.addAsset(id: 'remote-a', checksum: 'sha-a', ownerId: 'partner')),
    ]) {
      test('a $name server copy is never treated as archived', () async {
        await seedPhoto('a');
        configure(ctx.server);

        final outcome = await runAll();

        expect(outcome.skipped['a'], ArchiveBlockReason.remoteNotEligible);
        expect(deleteCalls(), isEmpty);
      });
    }
  });

  group('sealing and albums', () {
    test('a sealed snapshot that does not read back identically blocks the delete', () async {
      await seedPhoto('a');
      ctx.server.readbackOverride = (assetId, key, stored) => {...?stored, 'archiveSelected': true};

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.snapshotNotSynced);
      expect(ctx.server.calls.where((c) => c.startsWith('getMetadata')).length, 1);
      expect(deleteCalls(), isEmpty);
    });

    test('a sealed snapshot that changes on the server before the delete blocks it', () async {
      await seedPhoto('a');
      var reads = 0;
      ctx.server.readbackOverride = (assetId, key, stored) => ++reads == 1 ? stored : {...?stored, 'revision': 99};

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.snapshotNotSynced);
      expect(deleteCalls(), isEmpty);
    });

    Future<String> selectArchiveAlbum({ArchiveAlbumState state = ArchiveAlbumState.active}) async {
      final s = await scope();
      ctx.server.albums['remote-album'] = const ArchiveRemoteAlbum(id: 'remote-album', name: 'Trip', ownerId: 'admin');
      await ctx.repository.upsertAlbum(
        ArchiveAlbumRecord(
          sourceScopeId: s.sourceScopeId,
          albumLocalId: 'trip',
          serverProfileId: s.profileId,
          selected: true,
          remoteAlbumId: 'remote-album',
          lastLocalName: 'Trip',
          state: state,
        ),
      );
      return 'remote-album';
    }

    test('membership in every archive album is confirmed right before the delete', () async {
      final remoteAlbumId = await selectArchiveAlbum();
      await seedPhoto(
        'a',
        albums: [PlatformArchiveAlbum(id: 'trip', name: 'Trip', kind: 'album', isShared: false)],
      );
      ctx.server.albumAssets[remoteAlbumId] = {'remote-a'};

      final outcome = await runAll();

      expect(outcome.deleted, ['a']);
      expect(ctx.server.calls, contains('addAssets:remote-album:remote-a'));
    });

    test('a failed album confirmation blocks the delete', () async {
      await selectArchiveAlbum();
      await seedPhoto(
        'a',
        albums: [PlatformArchiveAlbum(id: 'trip', name: 'Trip', kind: 'album', isShared: false)],
      );
      ctx.server.failAlbumAdds.add('remote-a');

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.albumNotConfirmed);
      expect(deleteCalls(), isEmpty);
    });

    test('a missing archive album blocks the delete', () async {
      await selectArchiveAlbum(state: ArchiveAlbumState.remoteMissing);
      await seedPhoto(
        'a',
        albums: [PlatformArchiveAlbum(id: 'trip', name: 'Trip', kind: 'album', isShared: false)],
      );

      final outcome = await runAll();

      expect(outcome.deleted, isEmpty);
      expect(deleteCalls(), isEmpty);
    });
  });

  group('final recheck', () {
    test('a favorite change after sealing removes the item from the batch', () async {
      await seedPhoto('a');
      var sealed = false;
      ctx.server.beforeCall = (call) {
        if (call.startsWith('putMetadata')) {
          sealed = true;
        }
      };
      when(() => ctx.native.getResourceManifests(any())).thenAnswer((invocation) async {
        final ids = (invocation.positionalArguments.first as List).cast<String>();
        return [
          for (final id in ids) archiveManifest(['photo'], assetId: id, favorite: sealed),
        ];
      });

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.photosChanged);
      expect(deleteCalls(), isEmpty);
    });

    test('a resource change after sealing removes the item from the batch', () async {
      await seedPhoto('a');
      ctx.server.beforeCall = (call) {
        if (call.startsWith('addAssets') || call.startsWith('putMetadata')) {
          ctx.manifests['a'] = archiveManifest(['photo', 'adjustmentData'], assetId: 'a');
        }
      };

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.photosChanged);
      expect(deleteCalls(), isEmpty);
    });

    test('losing full access before the delete stops it', () async {
      await seedPhoto('a');
      ctx.server.beforeCall = (call) {
        if (call.startsWith('putMetadata')) {
          ctx.authorization = 'limited';
        }
      };

      final outcome = await runAll();

      expect(outcome.deleted, isEmpty);
      expect(deleteCalls(), isEmpty);
    });

    test('a server copy trashed after verification is caught by the second L2', () async {
      await seedPhoto('a');
      ctx.server.beforeCall = (call) {
        if (call.startsWith('putMetadata')) {
          ctx.server.trash('remote-a');
        }
      };

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.remoteNotEligible);
      expect(deleteCalls(), isEmpty);
    });

    test('a scope change before the delete prevents the delete call', () async {
      await seedPhoto('a');
      ctx.server.beforeCall = (call) async {
        if (call.startsWith('getMetadata')) {
          await bumpPhotosArchiveScopeGeneration();
        }
      };

      final outcome = await runAll();

      expect(outcome.stopReason, isNotNull);
      expect(outcome.skipped['a'], ArchiveBlockReason.scopeChanged);
      expect(deleteCalls(), isEmpty);
    });

    test('more than 15 minutes between the first proof and the delete expires the batch', () async {
      await seedPhoto('a');
      ctx.server.beforeCall = (call) {
        if (call.startsWith('putMetadata')) {
          now = now.add(const Duration(minutes: 16));
        }
      };

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.proofExpired);
      expect(deleteCalls(), isEmpty);
    });

    test('the proof expiring while the final recheck runs still blocks the delete', () async {
      await seedPhoto('a');
      var readbacks = 0;
      ctx.server.beforeCall = (call) {
        if (call.startsWith('getMetadata') && ++readbacks == 2) {
          now = now.add(const Duration(minutes: 16));
        }
      };

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.proofExpired);
      expect(deleteCalls(), isEmpty);
    });

    test('more than 10 minutes in the background expires the batch', () async {
      await seedPhoto('a');
      ctx.server.beforeCall = (call) {
        if (call.startsWith('putMetadata')) {
          sut.onAppPaused();
          now = now.add(const Duration(minutes: 11));
          sut.onAppResumed();
          now = now.subtract(const Duration(minutes: 11));
        }
      };

      final outcome = await runAll();

      expect(outcome.skipped['a'], ArchiveBlockReason.proofExpired);
      expect(deleteCalls(), isEmpty);
    });

    test('cancelling stops the operation, cancels hashing and deletes nothing', () async {
      await seedPhoto('a');
      ctx.reader.beforeRead = (_) => sut.cancel();

      final outcome = await runAll();

      expect(outcome.deleted, isEmpty);
      expect(deleteCalls(), isEmpty);
      expect(ctx.nativeCalls, contains('cancelHash'));
    });

    test('a retry after a cancel verifies the content again', () async {
      await seedPhoto('a');
      ctx.reader.beforeRead = (_) => sut.cancel();
      await runAll();
      ctx.reader.beforeRead = null;
      ctx.reader.calls.clear();

      final outcome = await runAll();

      expect(ctx.reader.calls, ['read:remote-a']);
      expect(outcome.deleted, ['a']);
    });
  });

  group('delete result', () {
    PlatformArchiveDeleteResult deleteResult(
      List<String> ids, {
      bool success = true,
      String? error,
      List<String>? absentAfter,
      String authAfter = 'authorized',
    }) => PlatformArchiveDeleteResult(
      requested: ids,
      changedBefore: const [],
      presentBefore: ids,
      success: success,
      error: error,
      absentAfter: absentAfter ?? ids,
      authBefore: 'authorized',
      authAfter: authAfter,
    );

    test('an authorization change during the delete is recorded as unknown', () async {
      await seedPhoto('a');
      ctx.onDelete = (ids) => deleteResult(ids, authAfter: 'limited');

      final outcome = await runAll();

      final s = await scope();
      expect(outcome.unknown, ['a']);
      expect((await ctx.repository.getAsset(s.sourceScopeId, 'a'))!.deletionState, ArchiveDeletionState.unknown);
      expect(await ctx.medium.db.localAssetRepository.get('a'), isNotNull);
    });

    test('an item still present after a successful delete is unknown', () async {
      await seedPhoto('a');
      ctx.onDelete = (ids) => deleteResult(ids, absentAfter: const []);

      final outcome = await runAll();

      expect(outcome.unknown, ['a']);
    });

    test('cancelling the system prompt pauses the operation and deletes nothing', () async {
      await seedPhoto('a');
      final seeded = (await ctx.repository.getAsset((await scope()).sourceScopeId, 'a'))!;
      await ctx.repository.upsertAsset(
        ArchiveAssetRecord(
          sourceScopeId: seeded.sourceScopeId,
          localId: seeded.localId,
          serverProfileId: seeded.serverProfileId,
          sourceAssetKey: seeded.sourceAssetKey,
          remoteId: seeded.remoteId,
          provisionalRevision: 1,
          provisionalContentHash: 'provisional-hash',
          provisionalSyncedHash: 'provisional-hash',
        ),
      );
      ctx.onDelete = (ids) => deleteResult(ids, success: false, error: 'USER_CANCELLED', absentAfter: const []);

      final outcome = await runAll();

      final s = await scope();
      final record = (await ctx.repository.getAsset(s.sourceScopeId, 'a'))!;
      expect(outcome.pausedByUser, isTrue);
      expect(outcome.deleted, isEmpty);
      expect(record.deletionState, ArchiveDeletionState.none);
      expect(record.provisionalRevision, 2);
      expect(record.provisionalContentHash, isNull);
      expect(record.provisionalSyncedHash, isNull);
    });
  });

  group('preview and start', () {
    test('preview never hashes or reads originals, so it cannot authorize a delete', () async {
      await seedPhoto('a');

      final preview = await sut.preview(ArchiveCleanupFilter(cutoff: now));

      expect(preview.estimatedEligible, ['a']);
      expect(ctx.reader.calls, isEmpty);
      expect(ctx.nativeCalls.where((c) => c.startsWith('hashResource')), isEmpty);
      expect(deleteCalls(), isEmpty);
    });

    test('preview stops when Photos access is limited', () async {
      await seedPhoto('a');
      ctx.authorization = 'limited';

      final preview = await sut.preview(ArchiveCleanupFilter(cutoff: now));

      expect(preview.stopReason, 'noFullAccess');
      expect(preview.estimatedEligible, isEmpty);
    });

    test('preview stops when the device or server sync fails', () async {
      await seedPhoto('a');
      syncSucceeds = false;

      final preview = await sut.preview(ArchiveCleanupFilter(cutoff: now));

      expect(preview.stopReason, 'syncFailed');
    });

    test('preview reports blocked items by reason', () async {
      await seedPhoto('a');
      await seedPhoto('edited');
      ctx.manifests['edited'] = archiveManifest(['photo', 'adjustmentData'], assetId: 'edited');
      await seedPhoto('hidden');
      ctx.manifests['hidden'] = archiveManifest(['photo'], assetId: 'hidden', hidden: true);

      final preview = await sut.preview(ArchiveCleanupFilter(cutoff: now));

      expect(preview.estimatedEligible, ['a']);
      expect(preview.blockedCounts, {ArchiveBlockReason.editedOriginalNotArchived: 1, ArchiveBlockReason.hidden: 1});
    });

    test('starting requires the typed count to match the number of items', () async {
      await seedPhoto('a');
      await seedPhoto('b');

      expect(() => sut.start(localIds: ['a', 'b'], confirmedCount: 1), throwsArgumentError);
      expect(deleteCalls(), isEmpty);
    });

    test('an item whose content cannot be hashed is never deleted', () async {
      await seedPhoto('a');
      ctx.hashes.remove('a|photo');

      final outcome = await runAll();

      expect(outcome.deleted, isEmpty);
      expect(deleteCalls(), isEmpty);
    });

    test('archive mode off stops before anything else', () async {
      await seedPhoto('a');
      await Store.put(StoreKey.photosArchiveEnabled, false);

      final preview = await sut.preview(ArchiveCleanupFilter(cutoff: now));

      expect(preview.stopReason, 'disabled');
    });
  });
}

class _UploadedQuerySpy extends PhotosArchiveRepository {
  final List<List<String>?> requests = [];

  _UploadedQuerySpy(super.db);

  @override
  Future<List<ArchiveUploadedAsset>> getUploadedAssets(String userId, {Iterable<String>? localIds}) {
    requests.add(localIds?.toList());
    return super.getUploadedAssets(userId, localIds: localIds);
  }
}

class _FailingOperationRepository extends PhotosArchiveRepository {
  _FailingOperationRepository(super.db);

  @override
  Future<void> createOperation({
    required String operationId,
    required ArchiveScope scope,
    required String authorization,
  }) => Future.error(StateError('database is locked'));
}
