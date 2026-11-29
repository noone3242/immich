import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/domain/utils/photos_archive.utils.dart';
import 'package:immich_mobile/platform/photos_archive_api.g.dart';

import 'photos_archive_fixtures.dart';

void main() {
  group('classifyArchiveManifest', () {
    final cases = <(String, List<String>, ArchiveClassification)>[
      ('plain photo', ['photo'], ArchiveClassification.photo),
      ('live photo', ['photo', 'pairedVideo'], ArchiveClassification.livePhoto),
      ('video', ['video'], ArchiveClassification.video),
      ('adjustment data', ['photo', 'adjustmentData'], ArchiveClassification.editedOriginalNotArchived),
      ('full size photo', ['photo', 'fullSizePhoto'], ArchiveClassification.editedOriginalNotArchived),
      ('full size video', ['video', 'fullSizeVideo'], ArchiveClassification.editedOriginalNotArchived),
      (
        'edited live photo',
        ['photo', 'pairedVideo', 'fullSizePairedVideo'],
        ArchiveClassification.editedOriginalNotArchived,
      ),
      ('adjustment base photo', ['photo', 'adjustmentBasePhoto'], ArchiveClassification.editedOriginalNotArchived),
      ('photo x2', ['photo', 'photo'], ArchiveClassification.unsupportedResourceSet),
      ('paired video x2', ['photo', 'pairedVideo', 'pairedVideo'], ArchiveClassification.unsupportedResourceSet),
      ('video x2', ['video', 'video'], ArchiveClassification.unsupportedResourceSet),
      ('raw plus jpeg', ['photo', 'alternatePhoto'], ArchiveClassification.unsupportedResourceSet),
      ('audio', ['audio'], ArchiveClassification.unsupportedResourceSet),
      ('unknown kind', ['unknown:19'], ArchiveClassification.unsupportedResourceSet),
      ('photo with unknown kind', ['photo', 'unknown:42'], ArchiveClassification.unsupportedResourceSet),
      ('empty resources', [], ArchiveClassification.unsupportedResourceSet),
    ];
    for (final (name, kinds, expected) in cases) {
      test('$name is $expected', () {
        expect(classifyArchiveManifest(archiveManifest(kinds)).classification, expected);
      });
    }

    test('not found is notFound, not hidden', () {
      expect(
        classifyArchiveManifest(archiveManifest(['photo'], found: false)).classification,
        ArchiveClassification.notFound,
      );
    });

    test('hidden is blocked explicitly even with a valid resource set', () {
      expect(
        classifyArchiveManifest(archiveManifest(['photo'], hidden: true)).classification,
        ArchiveClassification.hidden,
      );
    });

    test('limited authorization blocks cleanup but not archiving', () {
      final manifest = archiveManifest(['photo'], authorization: 'limited');
      expect(classifyArchiveManifest(manifest).classification, ArchiveClassification.noFullAccess);
      expect(classifyArchiveManifest(manifest, forCleanup: false).classification, ArchiveClassification.photo);
    });

    test('membership in a shared album blocks cleanup but not archiving', () {
      final manifest = archiveManifest(
        ['photo'],
        albums: [PlatformArchiveAlbum(id: 'shared', name: 'Family', kind: 'cloudShared', isShared: true)],
      );
      expect(classifyArchiveManifest(manifest).classification, ArchiveClassification.sharedOrNotInLibrary);
      expect(classifyArchiveManifest(manifest, forCleanup: false).classification, ArchiveClassification.photo);
    });

    for (final sourceType in [2, 4, 3]) {
      test('source type $sourceType outside the user library blocks cleanup', () {
        expect(
          classifyArchiveManifest(archiveManifest(['photo'], sourceType: sourceType)).classification,
          ArchiveClassification.sharedOrNotInLibrary,
        );
      });
    }

    test('live photo plan names primary and paired video kinds', () {
      final plan = classifyArchiveManifest(archiveManifest(['pairedVideo', 'photo']));
      expect(plan.primaryKind, 'photo');
      expect(plan.pairedVideoKind, 'pairedVideo');
    });
  });

  group('fingerprints', () {
    test('photos fingerprint changes when only the favorite changes', () {
      final before = archiveManifest(['photo']);
      final after = archiveManifest(['photo'], favorite: true);
      expect(archiveManifestFingerprint(before), archiveManifestFingerprint(after));
      expect(archivePhotosSnapshotFingerprint(before), isNot(archivePhotosSnapshotFingerprint(after)));
    });

    test('photos fingerprint changes when only the location changes', () {
      expect(
        archivePhotosSnapshotFingerprint(archiveManifest(['photo'])),
        isNot(archivePhotosSnapshotFingerprint(archiveManifest(['photo'], latitude: 10))),
      );
    });

    test('photos fingerprint changes when the album membership or album name changes', () {
      final album = PlatformArchiveAlbum(id: 'a1', name: 'Trip', kind: 'album', isShared: false);
      final renamed = PlatformArchiveAlbum(id: 'a1', name: 'Trip 2024', kind: 'album', isShared: false);
      final none = archivePhotosSnapshotFingerprint(archiveManifest(['photo']));
      final member = archivePhotosSnapshotFingerprint(archiveManifest(['photo'], albums: [album]));
      final memberRenamed = archivePhotosSnapshotFingerprint(archiveManifest(['photo'], albums: [renamed]));
      expect({none, member, memberRenamed}.length, 3);
    });

    test('manifest fingerprint keeps duplicate resources as a multiset', () {
      expect(
        archiveManifestFingerprint(archiveManifest(['photo'])),
        isNot(archiveManifestFingerprint(archiveManifest(['photo', 'photo']))),
      );
    });
  });

  group('snapshot content', () {
    ArchiveSnapshotInput input({PlatformResourceManifest? manifest, bool archiveSelected = false}) {
      final source = manifest ?? archiveManifest(['photo', 'pairedVideo'], favorite: true);
      return ArchiveSnapshotInput(
        sourceScopeId: 'scope',
        localId: 'local-1',
        manifest: source,
        plan: classifyArchiveManifest(source),
        remoteId: 'remote-still',
        motionRemoteId: 'remote-motion',
        archiveSelected: archiveSelected,
        archiveAlbumRemoteIds: const {'a1': 'remote-album'},
      );
    }

    test('provisional snapshot carries every captured Photos field and the unsupported list', () {
      final manifest = archiveManifest(
        ['photo', 'pairedVideo'],
        favorite: true,
        albums: [PlatformArchiveAlbum(id: 'a1', name: 'Trip', kind: 'album', isShared: false)],
      );
      final content = archiveSnapshotContent(input(manifest: manifest));
      expect(content['state'], 'provisional');
      expect(content['schemaVersion'], kArchiveSnapshotSchemaVersion);
      expect(content['source'], {'sourceScopeId': 'scope', 'localId': 'local-1'});
      expect(content['asset'], {
        'mediaType': 1,
        'mediaSubtypes': 0,
        'playbackStyle': 1,
        'pixelWidth': 4032,
        'pixelHeight': 3024,
        'durationMs': 0,
        'sourceType': 1,
        'representsBurst': false,
        'isHidden': false,
      });
      expect(content['time'], {
        'creationDate': '2023-11-14T22:13:20.123Z',
        'modificationDate': '2023-11-14T22:13:25.456Z',
      });
      expect(content['location'], {
        'latitude': '52.5',
        'longitude': '13.4',
        'altitude': '34.5',
        'horizontalAccuracy': '5.0',
      });
      expect(content['photosFavorite'], true);
      expect(content['archiveSelected'], false);
      expect(content['edit'], {'editState': 'unedited'});
      expect(content['albums'], [
        {'albumLocalId': 'a1', 'name': 'Trip', 'kind': 'album', 'archiveAlbum': true, 'remoteAlbumId': 'remote-album'},
      ]);
      final resources = (content['resources']! as List).cast<Map>();
      expect(resources.map((r) => r['role']), ['pairedVideo', 'primary']);
      expect(resources.map((r) => r['remoteId']), ['remote-motion', 'remote-still']);
      expect(resources.every((r) => !r.containsKey('sha1') && !r.containsKey('byteCount')), isTrue);
      expect(content['unsupported'], kArchiveUnsupportedFields);
      expect(content.containsKey('sealed'), isFalse);
    });

    test('content hash is stable when nothing changes and changes with the archive pick', () {
      final first = archiveSnapshotContentHash(archiveSnapshotContent(input()));
      final second = archiveSnapshotContentHash(archiveSnapshotContent(input()));
      final selected = archiveSnapshotContentHash(archiveSnapshotContent(input(archiveSelected: true)));
      expect(first, second);
      expect(selected, isNot(first));
    });

    test('sealed snapshot carries the verified digests and the sealing operation', () {
      final content = archiveSnapshotContent(
        input(),
        seal: ArchiveSealInfo(
          operationId: 'op',
          batchId: '1',
          sealedAt: DateTime.utc(2025, 1, 1),
          resources: const [
            ArchiveSealedResource(
              kind: 'photo',
              digest: ArchiveDigest(sha1: 'still-sha', byteCount: 10),
            ),
            ArchiveSealedResource(
              kind: 'pairedVideo',
              digest: ArchiveDigest(sha1: 'motion-sha', byteCount: 20),
            ),
          ],
        ),
      );
      expect(content['state'], 'sealed');
      final resources = (content['resources']! as List).cast<Map>();
      expect(resources.firstWhere((r) => r['kind'] == 'photo')['sha1'], 'still-sha');
      expect(resources.firstWhere((r) => r['kind'] == 'pairedVideo')['byteCount'], 20);
      final sealed = content['sealed']! as Map;
      expect(sealed['sealedByOperationId'], 'op');
      expect(sealed['sealedBatchId'], '1');
      expect(sealed['manifestFingerprint'], archiveManifestFingerprint(input().manifest));
    });

    test('snapshot comparison uses the full canonical content', () {
      final document = archiveSnapshotDocument(
        archiveSnapshotContent(input()),
        revision: 1,
        capturedAt: DateTime.utc(2025),
        appVersion: '1',
      );
      final withoutRevision = Map<String, Object?>.from(document)..remove('revision');
      expect(archiveSnapshotMatches({...document}, document), isTrue);
      expect(archiveSnapshotMatches(withoutRevision, document), isFalse);
      expect(archiveSnapshotMatches({...document, 'photosFavorite': false}, document), isFalse);
      expect(archiveSnapshotMatches(null, document), isFalse);
    });
  });

  group('keys', () {
    test('two assets with identical bytes get different keys in the same scope', () {
      final first = archiveMetadataKey(archiveSourceAssetKey('scope', 'local-a'));
      final second = archiveMetadataKey(archiveSourceAssetKey('scope', 'local-b'));
      expect(first, isNot(second));
      expect(first, startsWith('pa1.'));
      expect(first.length, 36);
    });

    test('scope id changes with the server profile', () {
      final a = archiveSourceScopeId(profileId: 'p1', userId: 'u', deviceId: 'd', libraryEpoch: 'e');
      final b = archiveSourceScopeId(profileId: 'p2', userId: 'u', deviceId: 'd', libraryEpoch: 'e');
      expect(a, isNot(b));
    });
  });

  group('archiveDeleteVerdict', () {
    PlatformArchiveDeleteResult result({
      bool success = true,
      String? error,
      List<String> presentBefore = const ['a'],
      List<String> absentAfter = const ['a'],
      String authBefore = 'authorized',
      String authAfter = 'authorized',
    }) => PlatformArchiveDeleteResult(
      requested: const ['a'],
      changedBefore: const [],
      presentBefore: presentBefore,
      success: success,
      error: error,
      absentAfter: absentAfter,
      authBefore: authBefore,
      authAfter: authAfter,
    );

    test('deleted only when present before, absent after, success and full access throughout', () {
      expect(archiveDeleteVerdict(result(), 'a'), ArchiveDeleteVerdict.deleted);
    });

    test('authorization change makes the result unknown', () {
      expect(archiveDeleteVerdict(result(authAfter: 'limited'), 'a'), ArchiveDeleteVerdict.unknown);
    });

    test('not present before is unknown, not deleted', () {
      expect(archiveDeleteVerdict(result(presentBefore: const []), 'a'), ArchiveDeleteVerdict.unknown);
    });

    test('still present after is unknown', () {
      expect(archiveDeleteVerdict(result(absentAfter: const []), 'a'), ArchiveDeleteVerdict.unknown);
    });

    test('user cancelling the system prompt is none', () {
      expect(
        archiveDeleteVerdict(result(success: false, error: 'USER_CANCELLED', absentAfter: const []), 'a'),
        ArchiveDeleteVerdict.none,
      );
    });

    test('other failures are unknown', () {
      expect(
        archiveDeleteVerdict(result(success: false, error: 'DELETE_FAILED', absentAfter: const []), 'a'),
        ArchiveDeleteVerdict.unknown,
      );
    });
  });
}
