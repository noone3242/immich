import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/models/user.model.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_queue.service.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_scope.service.dart';
import 'package:immich_mobile/domain/utils/photos_archive.utils.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/photos_archive_api.repository.dart';
import 'package:immich_mobile/platform/photos_archive_api.g.dart';
import 'package:mocktail/mocktail.dart';

import '../../utils/photos_archive_fixtures.dart';
import 'photos_archive_test_context.dart';

void main() {
  late ArchiveTestContext ctx;
  late PhotosArchiveQueueService sut;
  late bool foreground;
  late List<String> uploadedMotions;
  String? motionUploadResult;

  setUp(() async {
    ctx = await ArchiveTestContext.create();
    foreground = true;
    uploadedMotions = [];
    motionUploadResult = null;
    sut = PhotosArchiveQueueService(
      coordinator: ctx.coordinator,
      scopeService: ctx.scopeService,
      repository: ctx.repository,
      nativeApi: ctx.native,
      apiFactory: (scope) async => ctx.server,
      motionUploader: (scope, guard, localId) async {
        guard.check();
        uploadedMotions.add(localId);
        return motionUploadResult;
      },
      isForeground: () => foreground,
      serverSupportsArchive: () async => true,
      appVersion: 'test',
    );
  });

  tearDown(() async {
    await ctx.dispose();
  });

  Future<void> seedUploaded(
    String localId,
    String remoteId,
    String checksum, {
    List<String> kinds = const ['photo'],
    bool favorite = false,
    List<PlatformArchiveAlbum> albums = const [],
    String? livePhotoVideoId,
  }) async {
    await ctx.medium.newLocalAsset(id: localId, checksum: checksum, isFavorite: favorite);
    if (!ctx.server.assets.containsKey(remoteId)) {
      await ctx.medium.newRemoteAsset(id: remoteId, checksum: checksum, ownerId: 'admin');
      ctx.server.addAsset(id: remoteId, checksum: checksum, livePhotoVideoId: livePhotoVideoId);
    }
    ctx.manifests[localId] = archiveManifest(kinds, assetId: localId, favorite: favorite, albums: albums);
  }

  Future<ArchiveScope> scope() async => (await ctx.scopeService.resolve(authorization: 'authorized'))!;

  group('provisional snapshots', () {
    test('an uploaded asset gets its snapshot written and read back before it counts as synced', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a');

      final result = await sut.reconcile();

      final s = await scope();
      final key = archiveMetadataKey(archiveSourceAssetKey(s.sourceScopeId, 'local-a'));
      expect(result.synced, 1);
      expect(ctx.server.calls, containsAllInOrder(['putMetadata:remote-a:$key', 'getMetadata:remote-a:$key']));
      final record = await ctx.repository.getAsset(s.sourceScopeId, 'local-a');
      expect(record!.provisionalSynced, isTrue);
      expect(record.provisionalRevision, 1);
      expect(ctx.server.metadata['remote-a|$key']!['state'], 'provisional');
    });

    test('a readback that differs from the written snapshot is not marked synced', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a');
      ctx.server.readbackOverride = (assetId, key, stored) => {...?stored, 'photosFavorite': true};

      final result = await sut.reconcile();

      final s = await scope();
      final record = await ctx.repository.getAsset(s.sourceScopeId, 'local-a');
      expect(result.synced, 0);
      expect(record!.provisionalSynced, isFalse);
      expect(record.blockReason, ArchiveBlockReason.snapshotNotSynced);
    });

    test('an unchanged asset is not rewritten and its revision stays the same', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a');
      await sut.reconcile();
      ctx.server.calls.clear();

      await sut.reconcile();

      final s = await scope();
      expect(ctx.server.calls.where((c) => c.startsWith('putMetadata')), isEmpty);
      expect((await ctx.repository.getAsset(s.sourceScopeId, 'local-a'))!.provisionalRevision, 1);
    });

    test('two device assets with the same bytes keep separate snapshots on the shared remote asset', () async {
      final tripAlbum = PlatformArchiveAlbum(id: 'trip', name: 'Trip', kind: 'album', isShared: false);
      await seedUploaded('local-a', 'remote-a', 'sha-dup', favorite: true);
      await seedUploaded('local-b', 'remote-a', 'sha-dup', albums: [tripAlbum]);

      await sut.reconcile();

      final s = await scope();
      final keyA = archiveMetadataKey(archiveSourceAssetKey(s.sourceScopeId, 'local-a'));
      final keyB = archiveMetadataKey(archiveSourceAssetKey(s.sourceScopeId, 'local-b'));
      expect(keyA, isNot(keyB));
      final snapshotA = ctx.server.metadata['remote-a|$keyA']!;
      final snapshotB = ctx.server.metadata['remote-a|$keyB']!;
      expect(snapshotA['photosFavorite'], true);
      expect(snapshotB['photosFavorite'], false);
      expect(snapshotA['albums']! as List, isEmpty);
      expect(((snapshotB['albums']! as List).single as Map)['albumLocalId'], 'trip');
    });

    test('a snapshot is written for a deduplicated upload just like a fresh upload', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a');
      await seedUploaded('local-dup', 'remote-a', 'sha-a');

      final result = await sut.reconcile();

      expect(result.synced, 2);
      expect(ctx.server.calls.where((c) => c.startsWith('putMetadata:remote-a')).length, 2);
    });

    test('works without iCloud ids, as on iOS 15', () async {
      await ctx.medium.newLocalAsset(id: 'local-15', checksum: 'sha-15', iCloudId: null);
      await ctx.medium.newRemoteAsset(id: 'remote-15', checksum: 'sha-15', ownerId: 'admin');
      ctx.server.addAsset(id: 'remote-15', checksum: 'sha-15');
      ctx.manifests['local-15'] = archiveManifest(['photo'], assetId: 'local-15');

      final result = await sut.reconcile();

      expect(result.synced, 1);
    });
  });

  group('after sealing or removal', () {
    test('a provisional rewrite after a seal uses a newer revision than the sealed one', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a');
      await sut.reconcile();
      final s = await scope();
      final record = (await ctx.repository.getAsset(s.sourceScopeId, 'local-a'))!;
      await ctx.repository.upsertAsset(
        ArchiveAssetRecord(
          sourceScopeId: record.sourceScopeId,
          localId: record.localId,
          serverProfileId: record.serverProfileId,
          sourceAssetKey: record.sourceAssetKey,
          remoteId: record.remoteId,
          provisionalRevision: 2,
          lastL3Result: 'sealed',
        ),
      );

      await sut.reconcile();

      final key = archiveMetadataKey(record.sourceAssetKey);
      expect((await ctx.repository.getAsset(s.sourceScopeId, 'local-a'))!.provisionalRevision, 3);
      expect(ctx.server.metadata['remote-a|$key']!['revision'], 3);
    });

    test('an asset removed in Photos is marked deleted and the removal is noted on its snapshot', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a');
      await seedUploaded('local-b', 'remote-b', 'sha-b');
      await sut.reconcile();
      await ctx.medium.db.customStatement("DELETE FROM local_asset_entity WHERE id = 'local-a'");
      ctx.manifests.remove('local-a');

      await sut.reconcile();

      final s = await scope();
      final record = (await ctx.repository.getAsset(s.sourceScopeId, 'local-a'))!;
      final key = archiveMetadataKey(record.sourceAssetKey);
      expect(record.deletionState, ArchiveDeletionState.deleted);
      expect(ctx.server.metadata['remote-a|$key']!['removedFromPhotosAt'], isNotNull);
      expect((await ctx.repository.getAsset(s.sourceScopeId, 'local-b'))!.deletionState, ArchiveDeletionState.none);
    });

    test('missing assets are not marked removed without full Photos access', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a');
      await seedUploaded('local-b', 'remote-b', 'sha-b');
      await sut.reconcile();
      await ctx.medium.db.customStatement("DELETE FROM local_asset_entity WHERE id = 'local-a'");
      ctx.manifests.remove('local-a');
      ctx.authorization = 'limited';

      await sut.reconcile();

      final s = await ctx.scopeService.resolve(authorization: 'limited');
      expect((await ctx.repository.getAsset(s!.sourceScopeId, 'local-a'))!.deletionState, ArchiveDeletionState.none);
    });
  });

  group('restored from Recently Deleted', () {
    test('a deleted record whose asset reappears is reconciled again and keeps its key', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a');
      await sut.reconcile();
      final s = await scope();
      final record = (await ctx.repository.getAsset(s.sourceScopeId, 'local-a'))!;
      await ctx.repository.upsertAsset(
        ArchiveAssetRecord(
          sourceScopeId: record.sourceScopeId,
          localId: record.localId,
          serverProfileId: record.serverProfileId,
          sourceAssetKey: record.sourceAssetKey,
          remoteId: record.remoteId,
          provisionalRevision: record.provisionalRevision,
          provisionalContentHash: record.provisionalContentHash,
          provisionalSyncedHash: record.provisionalSyncedHash,
          lastL3Result: 'sealed',
          lastL3At: DateTime(2025),
          deletionState: ArchiveDeletionState.deleted,
          localDeletedAt: DateTime(2025),
        ),
      );
      ctx.manifests['local-a'] = archiveManifest(
        ['photo'],
        assetId: 'local-a',
        favorite: true,
        albums: [PlatformArchiveAlbum(id: 'trip', name: 'Trip', kind: 'album', isShared: false)],
      );
      ctx.server.calls.clear();

      await sut.reconcile();

      final restored = (await ctx.repository.getAsset(s.sourceScopeId, 'local-a'))!;
      final key = archiveMetadataKey(record.sourceAssetKey);
      expect(restored.deletionState, ArchiveDeletionState.none);
      expect(restored.sourceAssetKey, record.sourceAssetKey);
      expect(restored.lastL3At, DateTime(2025));
      expect(ctx.server.calls, contains('setFavorite:remote-a'));
      expect(ctx.server.metadata['remote-a|$key']!['photosFavorite'], true);
      expect(((ctx.server.metadata['remote-a|$key']!['albums']! as List).single as Map)['albumLocalId'], 'trip');
    });

    test('a deleted record stays deleted while Photos still cannot find the asset', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a');
      await sut.reconcile();
      final s = await scope();
      final record = (await ctx.repository.getAsset(s.sourceScopeId, 'local-a'))!;
      await ctx.repository.upsertAsset(
        ArchiveAssetRecord(
          sourceScopeId: record.sourceScopeId,
          localId: record.localId,
          serverProfileId: record.serverProfileId,
          sourceAssetKey: record.sourceAssetKey,
          remoteId: record.remoteId,
          deletionState: ArchiveDeletionState.deleted,
        ),
      );
      ctx.manifests.remove('local-a');

      await sut.reconcile();

      expect((await ctx.repository.getAsset(s.sourceScopeId, 'local-a'))!.deletionState, ArchiveDeletionState.deleted);
    });
  });

  group('single writer', () {
    test('cleanup waits for an in-flight snapshot write and later reconciles are deferred', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a');
      final release = Completer<void>();
      final events = <String>[];
      ctx.server.beforeCall = (call) async {
        if (call.startsWith('putMetadata')) {
          events.add('put-start');
          await release.future;
          events.add('put-end');
        }
      };

      final reconcile = sut.reconcile();
      await pumpEventQueue();
      final begin = ctx.coordinator.beginCleanup().then((_) => events.add('cleanup-begun'));
      await pumpEventQueue();
      expect(events, ['put-start']);

      release.complete();
      await begin;
      final first = await reconcile;
      expect(events, ['put-start', 'put-end', 'cleanup-begun']);
      expect(first.ran, isFalse);

      ctx.server.calls.clear();
      final duringCleanup = await sut.reconcile();
      expect(duringCleanup.skippedReason, 'cleanup running');
      expect(ctx.server.calls, isEmpty);

      ctx.server.beforeCall = null;
      await ctx.coordinator.endCleanup();
      await ctx.coordinator.deferredReconcile;
      expect(ctx.server.calls.where((c) => c.startsWith('putMetadata')), isNotEmpty);
    });
  });

  group('archive picks', () {
    test('a Photos favorite becomes an Immich favorite once and is recorded as an archive pick', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a', favorite: true);

      await sut.reconcile();

      final s = await scope();
      final record = await ctx.repository.getAsset(s.sourceScopeId, 'local-a');
      expect(ctx.server.calls.where((c) => c == 'setFavorite:remote-a').length, 1);
      expect(record!.archiveSelected, isTrue);
      expect(record.photosFavoriteLastSeen, isTrue);
    });

    test('unfavoriting in Photos only updates the snapshot, never the Immich favorite', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a', favorite: true);
      await sut.reconcile();
      ctx.server.calls.clear();
      ctx.manifests['local-a'] = archiveManifest(['photo'], assetId: 'local-a');

      await sut.reconcile();

      final s = await scope();
      final key = archiveMetadataKey(archiveSourceAssetKey(s.sourceScopeId, 'local-a'));
      expect(ctx.server.calls.where((c) => c.startsWith('setFavorite')), isEmpty);
      expect(ctx.server.assets['remote-a']!.isFavorite, isTrue);
      expect(ctx.server.metadata['remote-a|$key']!['photosFavorite'], false);
      expect(ctx.server.metadata['remote-a|$key']!['archiveSelected'], true);
    });

    test('an Immich unfavorite is not overwritten while the Photos favorite stays on', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a', favorite: true);
      await sut.reconcile();
      ctx.server.unfavorite('remote-a');
      ctx.server.calls.clear();

      await sut.reconcile();

      expect(ctx.server.calls.where((c) => c.startsWith('setFavorite')), isEmpty);
      expect(ctx.server.assets['remote-a']!.isFavorite, isFalse);
    });

    test('the favorite edge is retried when the favorite request fails', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a', favorite: true);
      ctx.server.beforeCall = (call) {
        if (call.startsWith('setFavorite')) {
          throw const ArchiveApiException('offline');
        }
      };

      await sut.reconcile();

      final s = await scope();
      final record = await ctx.repository.getAsset(s.sourceScopeId, 'local-a');
      expect(record!.photosFavoriteLastSeen, isFalse);
      expect(record.blockReason, ArchiveBlockReason.networkError);
      expect(record.nextAttemptAt, isNotNull);
    });
  });

  group('archive albums', () {
    Future<void> selectAlbum(String albumId, String name, {String? linkedRemoteAlbumId}) async {
      await ctx.medium.newLocalAlbum(id: albumId, name: name, linkedRemoteAlbumId: linkedRemoteAlbumId);
      final s = await scope();
      await ctx.repository.upsertAlbum(
        ArchiveAlbumRecord(
          sourceScopeId: s.sourceScopeId,
          albumLocalId: albumId,
          serverProfileId: s.profileId,
          selected: true,
          lastLocalName: name,
        ),
      );
    }

    test('two Photos albums with the same name get two Immich albums, never matched by name', () async {
      ctx.server.albums['existing'] = const ArchiveRemoteAlbum(id: 'existing', name: 'Trip', ownerId: 'admin');
      await selectAlbum('album-1', 'Trip');
      await selectAlbum('album-2', 'Trip');

      await sut.reconcile();

      final s = await scope();
      final records = await ctx.repository.getAlbums(s.sourceScopeId);
      expect(ctx.server.calls.where((c) => c == 'createAlbum:Trip').length, 2);
      expect(records.map((r) => r.remoteAlbumId).toSet().length, 2);
      expect(records.map((r) => r.remoteAlbumId), isNot(contains('existing')));
    });

    test('album members are added to the mapped Immich album', () async {
      await selectAlbum('album-1', 'Trip');
      await seedUploaded(
        'local-a',
        'remote-a',
        'sha-a',
        albums: [PlatformArchiveAlbum(id: 'album-1', name: 'Trip', kind: 'album', isShared: false)],
      );

      await sut.reconcile();

      final s = await scope();
      final remoteAlbumId = (await ctx.repository.getAlbums(s.sourceScopeId)).single.remoteAlbumId!;
      expect(ctx.server.albumAssets[remoteAlbumId], {'remote-a'});
    });

    test('renames follow Photos only while the Immich name is still the last pushed name', () async {
      await selectAlbum('album-1', 'Trip');
      await sut.reconcile();
      final s = await scope();
      final remoteAlbumId = (await ctx.repository.getAlbums(s.sourceScopeId)).single.remoteAlbumId!;

      await ctx.medium.db.customStatement("UPDATE local_album_entity SET name = 'Trip 2024' WHERE id = 'album-1'");
      await sut.reconcile();
      expect(ctx.server.albums[remoteAlbumId]!.name, 'Trip 2024');

      ctx.server.albums[remoteAlbumId] = ArchiveRemoteAlbum(id: remoteAlbumId, name: 'My edit', ownerId: 'admin');
      await ctx.medium.db.customStatement("UPDATE local_album_entity SET name = 'Trip 2025' WHERE id = 'album-1'");
      ctx.server.calls.clear();
      await sut.reconcile();
      expect(ctx.server.albums[remoteAlbumId]!.name, 'My edit');
      expect(ctx.server.calls.where((c) => c.startsWith('renameAlbum')), isEmpty);
    });

    test('a missing Immich album is marked remoteMissing and blocks its members', () async {
      await selectAlbum('album-1', 'Trip');
      await sut.reconcile();
      final s = await scope();
      final remoteAlbumId = (await ctx.repository.getAlbums(s.sourceScopeId)).single.remoteAlbumId!;
      ctx.server.albums.remove(remoteAlbumId);
      await seedUploaded(
        'local-a',
        'remote-a',
        'sha-a',
        albums: [PlatformArchiveAlbum(id: 'album-1', name: 'Trip', kind: 'album', isShared: false)],
      );

      await sut.reconcile();

      expect((await ctx.repository.getAlbums(s.sourceScopeId)).single.state, ArchiveAlbumState.remoteMissing);
      expect(
        (await ctx.repository.getAsset(s.sourceScopeId, 'local-a'))!.blockReason,
        ArchiveBlockReason.albumRemoteMissing,
      );
    });

    test('a deleted Photos album keeps its Immich album and membership', () async {
      await selectAlbum('album-1', 'Trip');
      await seedUploaded(
        'local-a',
        'remote-a',
        'sha-a',
        albums: [PlatformArchiveAlbum(id: 'album-1', name: 'Trip', kind: 'album', isShared: false)],
      );
      await sut.reconcile();
      final s = await scope();
      final remoteAlbumId = (await ctx.repository.getAlbums(s.sourceScopeId)).single.remoteAlbumId!;

      await ctx.medium.db.customStatement("DELETE FROM local_album_entity WHERE id = 'album-1'");
      ctx.manifests['local-a'] = archiveManifest(['photo'], assetId: 'local-a');
      await sut.reconcile();

      expect((await ctx.repository.getAlbums(s.sourceScopeId)).single.state, ArchiveAlbumState.localDeleted);
      expect(ctx.server.albums.containsKey(remoteAlbumId), isTrue);
      expect(ctx.server.albumAssets[remoteAlbumId], {'remote-a'});
    });

    test('a linked remote album owned by the user is reused instead of creating one', () async {
      await ctx.medium.newRemoteAlbum(id: 'linked', name: 'Trip', ownerId: 'admin');
      ctx.server.albums['linked'] = const ArchiveRemoteAlbum(id: 'linked', name: 'Trip', ownerId: 'admin');
      await selectAlbum('album-1', 'Trip', linkedRemoteAlbumId: 'linked');

      await sut.reconcile();

      final s = await scope();
      expect(ctx.server.calls.where((c) => c.startsWith('createAlbum')), isEmpty);
      expect((await ctx.repository.getAlbums(s.sourceScopeId)).single.remoteAlbumId, 'linked');
    });

    test('one linked remote album is never shared by two archive albums', () async {
      await ctx.medium.newRemoteAlbum(id: 'linked', name: 'Trip', ownerId: 'admin');
      ctx.server.albums['linked'] = const ArchiveRemoteAlbum(id: 'linked', name: 'Trip', ownerId: 'admin');
      await selectAlbum('album-1', 'Trip', linkedRemoteAlbumId: 'linked');
      await selectAlbum('album-2', 'Trip', linkedRemoteAlbumId: 'linked');

      await sut.reconcile();

      final s = await scope();
      final remoteIds = (await ctx.repository.getAlbums(s.sourceScopeId)).map((r) => r.remoteAlbumId).toSet();
      expect(remoteIds.length, 2);
      expect(ctx.server.calls.where((c) => c == 'createAlbum:Trip').length, 1);
    });

    test('a linked remote album owned by someone else is not reused', () async {
      await ctx.medium.newUser(id: 'partner');
      await ctx.medium.newRemoteAlbum(id: 'linked', name: 'Trip', ownerId: 'partner');
      ctx.server.albums['linked'] = const ArchiveRemoteAlbum(id: 'linked', name: 'Trip', ownerId: 'partner');
      await selectAlbum('album-1', 'Trip', linkedRemoteAlbumId: 'linked');

      await sut.reconcile();

      expect(ctx.server.calls.where((c) => c == 'createAlbum:Trip').length, 1);
    });
  });

  group('Live Photo repair', () {
    Future<void> seedLive({String? linkedVideo}) async {
      await seedUploaded(
        'local-live',
        'remote-still',
        'sha-still',
        kinds: ['photo', 'pairedVideo'],
        livePhotoVideoId: linkedVideo,
      );
      ctx.setLocalHash('local-live', 'pairedVideo', 'sha-motion', 100);
    }

    test('links a qualified video that already exists on the server and reads it back', () async {
      await seedLive();
      await ctx.medium.newRemoteAsset(id: 'remote-motion', checksum: 'sha-motion', ownerId: 'admin');
      ctx.server.addAsset(id: 'remote-motion', checksum: 'sha-motion');

      await sut.reconcile();

      final s = await scope();
      expect(ctx.server.calls, contains('setLivePhotoVideoId:remote-still:remote-motion'));
      expect(ctx.server.calls.last, isNot('setLivePhotoVideoId:remote-still:remote-motion'));
      expect(uploadedMotions, isEmpty);
      final record = await ctx.repository.getAsset(s.sourceScopeId, 'local-live');
      expect(record!.motionRemoteId, 'remote-motion');
      expect(record.blockReason, isNull);
    });

    for (final (name, configure) in <(String, void Function(FakeArchiveServer))>[
      ('trashed', (server) => server.trash('remote-motion')),
      ('offline', (server) => server.addAsset(id: 'remote-motion', checksum: 'sha-motion', isOffline: true)),
      ('locked', (server) => server.addAsset(id: 'remote-motion', checksum: 'sha-motion', isLocked: true)),
    ]) {
      test('does not reuse a $name video with the same checksum and uploads a new one instead', () async {
        await seedLive();
        await ctx.medium.newRemoteAsset(id: 'remote-motion', checksum: 'sha-motion', ownerId: 'admin');
        ctx.server.addAsset(id: 'remote-motion', checksum: 'sha-motion');
        configure(ctx.server);

        await sut.reconcile();

        final s = await scope();
        expect(uploadedMotions, ['local-live']);
        expect(ctx.server.calls.where((c) => c.startsWith('setLivePhotoVideoId')), isEmpty);
        expect(
          (await ctx.repository.getAsset(s.sourceScopeId, 'local-live'))!.blockReason,
          ArchiveBlockReason.livePhotoMotionMissing,
        );
      });
    }

    test('does not reuse a video owned by someone else', () async {
      await seedLive();
      await ctx.medium.newUser(id: 'partner');
      await ctx.medium.newRemoteAsset(id: 'remote-motion', checksum: 'sha-motion', ownerId: 'partner');
      ctx.server.addAsset(id: 'remote-motion', checksum: 'sha-motion', ownerId: 'partner');

      await sut.reconcile();

      expect(uploadedMotions, ['local-live']);
      expect(ctx.server.calls.where((c) => c.startsWith('setLivePhotoVideoId')), isEmpty);
    });

    test('links a freshly uploaded hidden video when no qualified copy exists', () async {
      await seedLive();
      motionUploadResult = 'uploaded-motion';
      ctx.server.addAsset(id: 'uploaded-motion', checksum: 'sha-motion');

      await sut.reconcile();

      expect(ctx.server.calls, contains('setLivePhotoVideoId:remote-still:uploaded-motion'));
    });

    test('an unchanged, already linked Live Photo is not rehashed on the next reconcile', () async {
      await seedLive();
      await ctx.medium.newRemoteAsset(id: 'remote-motion', checksum: 'sha-motion', ownerId: 'admin');
      ctx.server.addAsset(id: 'remote-motion', checksum: 'sha-motion');
      await sut.reconcile();
      ctx.nativeCalls.clear();
      ctx.server.calls.clear();
      ctx.manifests['local-live'] = archiveManifest(['photo', 'pairedVideo'], assetId: 'local-live', favorite: true);

      await sut.reconcile();

      final s = await scope();
      final record = (await ctx.repository.getAsset(s.sourceScopeId, 'local-live'))!;
      final key = archiveMetadataKey(record.sourceAssetKey);
      expect(ctx.nativeCalls.where((c) => c.startsWith('hashResource')), isEmpty);
      expect(uploadedMotions, isEmpty);
      expect(ctx.server.calls.where((c) => c.startsWith('setLivePhotoVideoId')), isEmpty);
      expect(record.motionRemoteId, 'remote-motion');
      expect(record.blockReason, isNull);
      expect(ctx.server.metadata['remote-still|$key']!['photosFavorite'], true);
    });

    test('a changed Live Photo source is checked again', () async {
      await seedLive();
      await ctx.medium.newRemoteAsset(id: 'remote-motion', checksum: 'sha-motion', ownerId: 'admin');
      ctx.server.addAsset(id: 'remote-motion', checksum: 'sha-motion');
      await sut.reconcile();
      ctx.nativeCalls.clear();
      ctx.manifests['local-live'] = archiveManifest(['photo', 'pairedVideo', 'adjustmentData'], assetId: 'local-live');

      await sut.reconcile();

      expect(ctx.nativeCalls.where((c) => c.startsWith('hashResource')), isEmpty);
      ctx.manifests['local-live'] = archiveManifest(['pairedVideo', 'photo'], assetId: 'local-live', favorite: true);
      await sut.reconcile();
      expect(ctx.nativeCalls.where((c) => c.startsWith('hashResource:local-live:pairedVideo')), isNotEmpty);
    });

    test('does not call PUT when the still already links the qualified video', () async {
      await seedLive(linkedVideo: 'remote-motion');
      ctx.server.addAsset(id: 'remote-motion', checksum: 'sha-motion');

      await sut.reconcile();

      expect(ctx.server.calls.where((c) => c.startsWith('setLivePhotoVideoId')), isEmpty);
      expect(uploadedMotions, isEmpty);
    });
  });

  group('scope and foreground guards', () {
    test('does nothing in the background', () async {
      foreground = false;
      await seedUploaded('local-a', 'remote-a', 'sha-a', favorite: true);

      final result = await sut.reconcile();

      expect(result.ran, isFalse);
      expect(ctx.server.calls, isEmpty);
      verifyNever(() => ctx.native.getResourceManifests(any()));
      verifyNever(() => ctx.native.getAuthorizationStatus());
    });

    test('does nothing when archive mode is off', () async {
      await Store.put(StoreKey.photosArchiveEnabled, false);
      await seedUploaded('local-a', 'remote-a', 'sha-a');

      final result = await sut.reconcile();

      expect(result.ran, isFalse);
      expect(ctx.server.calls, isEmpty);
    });

    test('a scope change before a request means the request is never sent', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a');
      when(() => ctx.native.getResourceManifests(any())).thenAnswer((invocation) async {
        await bumpPhotosArchiveScopeGeneration();
        final ids = (invocation.positionalArguments.first as List).cast<String>();
        return [for (final id in ids) ctx.manifests[id]!];
      });

      final result = await sut.reconcile();

      expect(result.ran, isFalse);
      expect(ctx.server.calls.where((c) => c.startsWith('putMetadata')), isEmpty);
    });

    test('a scope change after the response discards the result instead of writing it', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a');
      ctx.server.beforeCall = (call) async {
        if (call.startsWith('getMetadata')) {
          await bumpPhotosArchiveScopeGeneration();
        }
      };

      final result = await sut.reconcile();

      final s = await scope();
      expect(result.ran, isFalse);
      expect(ctx.server.calls.where((c) => c.startsWith('getMetadata')).length, 1);
      expect(await ctx.repository.getAssetsForScope(s.sourceScopeId), isEmpty);
    });

    test('logging out mid-run stops the run and keeps the new scope clean', () async {
      await seedUploaded('local-a', 'remote-a', 'sha-a');
      await seedUploaded('local-b', 'remote-b', 'sha-b');
      var puts = 0;
      ctx.server.beforeCall = (call) async {
        if (call.startsWith('putMetadata') && ++puts == 2) {
          await bumpPhotosArchiveScopeGeneration();
        }
      };

      final result = await sut.reconcile();

      final s = await scope();
      final records = await ctx.repository.getAssetsForScope(s.sourceScopeId);
      expect(result.ran, isFalse);
      expect(ctx.server.calls.where((c) => c.startsWith('putMetadata')).length, 2);
      expect(records.where((r) => r.provisionalSynced).length, 1);
    });
  });

  group('server profiles', () {
    test('logging in to another server creates a new profile and scope and bumps the generation', () async {
      final first = await scope();
      await Store.put(StoreKey.serverUrl, 'https://other.example.com');
      await Store.put(StoreKey.serverEndpoint, 'https://other.example.com/api');

      final second = await scope();

      expect(second.profileId, isNot(first.profileId));
      expect(second.sourceScopeId, isNot(first.sourceScopeId));
      expect(second.generation, greaterThan(first.generation));
    });

    test('a different user on the same server gets a new profile', () async {
      final first = await scope();
      await ctx.medium.newUser(id: 'other-user');
      await Store.put(
        StoreKey.currentUser,
        UserDto(
          id: 'other-user',
          email: 'other@example.com',
          name: 'other',
          isAdmin: false,
          updatedAt: DateTime(2021),
          profileChangedAt: DateTime(2021),
          avatarColor: AvatarColor.green,
        ),
      );

      final second = await scope();

      expect(second.profileId, isNot(first.profileId));
    });

    test('switching between the configured local and external endpoint keeps the profile and scope', () async {
      final first = await scope();
      await Store.put(StoreKey.serverEndpoint, kArchiveExternalEndpoint);

      final second = await scope();

      expect(second.profileId, first.profileId);
      expect(second.sourceScopeId, first.sourceScopeId);
      expect(second.generation, first.generation);
    });

    test('an endpoint outside the profile aliases is rejected', () async {
      final s = await scope();
      final outside = ArchiveScope(
        profileId: s.profileId,
        userId: s.userId,
        deviceId: s.deviceId,
        sourceScopeId: s.sourceScopeId,
        generation: s.generation,
        endpoint: 'https://evil.example.com/api',
        endpointAliases: s.endpointAliases,
      );
      expect(
        () => PhotosArchiveApiRepository.forScope(outside, MockClient((_) async => http.Response('', 500))),
        throwsA(isA<ArchiveScopeChangedException>()),
      );

      await Store.put(StoreKey.serverEndpoint, 'https://evil.example.com/api');
      expect(() => ArchiveTaskGuard(s).check(), throwsA(isA<ArchiveScopeChangedException>()));
    });

    test('a stale task from the old profile fails its pre-request check', () async {
      final first = await scope();
      final guard = ArchiveTaskGuard(first);
      await Store.put(StoreKey.serverUrl, 'https://other.example.com');
      await Store.put(StoreKey.serverEndpoint, 'https://other.example.com/api');
      await scope();

      expect(guard.check, throwsA(isA<ArchiveScopeChangedException>()));
    });

    test('a task bound to a profile that is no longer active is rejected', () async {
      final s = await scope();
      final guard = ArchiveTaskGuard(s);
      await Store.put(StoreKey.photosArchiveActiveProfileId, 'another-profile');

      expect(guard.check, throwsA(isA<ArchiveScopeChangedException>()));
    });

    test('enabling archive mode only touches archive keys', () async {
      await Store.put(StoreKey.photosArchiveEnabled, false);
      final before = Store.get(StoreKey.photosArchiveScopeGeneration, 0);

      await ctx.scopeService.setEnabled(true);

      expect(Store.get(StoreKey.photosArchiveEnabled), isTrue);
      expect(Store.get(StoreKey.photosArchiveScopeGeneration), before + 1);
      expect(Store.tryGet(StoreKey.legacySyncAlbums), isNull);
    });
  });
}
