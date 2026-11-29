import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/platform/photos_archive_api.g.dart';

const kArchiveMetadataKeyPrefix = 'pa1.';
const kArchiveSnapshotSchemaVersion = 1;
const kArchiveAuthorized = 'authorized';

const kArchiveUnsupportedFields = [
  'originalBeforeEdits',
  'adjustmentData',
  'captionAndTitle',
  'keywords',
  'peopleAndFaces',
  'memories',
  'albumFolderHierarchy',
  'sharedLibraryMembership',
];

const _editedKinds = {
  'adjustmentData',
  'fullSizePhoto',
  'fullSizeVideo',
  'fullSizePairedVideo',
  'adjustmentBasePhoto',
  'adjustmentBaseVideo',
  'adjustmentBasePairedVideo',
};

String _truncatedSha256(String input) => sha256.convert(utf8.encode(input)).toString().substring(0, 32);

String archiveSourceScopeId({
  required String profileId,
  required String userId,
  required String deviceId,
  required String libraryEpoch,
}) => _truncatedSha256('$profileId|$userId|$deviceId|$libraryEpoch');

String archiveSourceAssetKey(String sourceScopeId, String localId) => _truncatedSha256('$sourceScopeId|$localId');

String archiveMetadataKey(String sourceAssetKey) => '$kArchiveMetadataKeyPrefix$sourceAssetKey';

String canonicalizeArchiveUrl(String url) {
  final trimmed = url.trim();
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.host.isEmpty) {
    return trimmed.replaceAll(RegExp(r'/+$'), '').toLowerCase();
  }
  final path = uri.path.replaceAll(RegExp(r'/+$'), '');
  final port = uri.hasPort ? ':${uri.port}' : '';
  return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}$port$path';
}

class ArchiveResourcePlan {
  final ArchiveClassification classification;
  final String? primaryKind;
  final String? pairedVideoKind;

  const ArchiveResourcePlan(this.classification, {this.primaryKind, this.pairedVideoKind});

  bool get isLivePhoto => pairedVideoKind != null;
}

Map<String, int> archiveResourceKindCounts(PlatformResourceManifest manifest) {
  final counts = <String, int>{};
  for (final resource in manifest.resources) {
    counts[resource.kind] = (counts[resource.kind] ?? 0) + 1;
  }
  return counts;
}

bool _countsEqual(Map<String, int> counts, Map<String, int> expected) {
  if (counts.length != expected.length) {
    return false;
  }
  return expected.entries.every((entry) => counts[entry.key] == entry.value);
}

const kPhotosSourceTypeUserLibrary = 1;

bool isSharedOrNotInLibrary(PlatformResourceManifest manifest) =>
    manifest.sourceType != kPhotosSourceTypeUserLibrary ||
    manifest.albums.any((album) => album.isShared || album.kind == 'cloudShared');

ArchiveResourcePlan classifyArchiveManifest(PlatformResourceManifest manifest, {bool forCleanup = true}) {
  if (!manifest.found) {
    return const ArchiveResourcePlan(ArchiveClassification.notFound);
  }
  if (manifest.isHidden) {
    return const ArchiveResourcePlan(ArchiveClassification.hidden);
  }
  if (forCleanup && manifest.authorization != kArchiveAuthorized) {
    return const ArchiveResourcePlan(ArchiveClassification.noFullAccess);
  }
  if (forCleanup && isSharedOrNotInLibrary(manifest)) {
    return const ArchiveResourcePlan(ArchiveClassification.sharedOrNotInLibrary);
  }
  final counts = archiveResourceKindCounts(manifest);
  if (_countsEqual(counts, const {'photo': 1})) {
    return const ArchiveResourcePlan(ArchiveClassification.photo, primaryKind: 'photo');
  }
  if (_countsEqual(counts, const {'photo': 1, 'pairedVideo': 1})) {
    return const ArchiveResourcePlan(
      ArchiveClassification.livePhoto,
      primaryKind: 'photo',
      pairedVideoKind: 'pairedVideo',
    );
  }
  if (_countsEqual(counts, const {'video': 1})) {
    return const ArchiveResourcePlan(ArchiveClassification.video, primaryKind: 'video');
  }
  if (counts.keys.any(_editedKinds.contains)) {
    return const ArchiveResourcePlan(ArchiveClassification.editedOriginalNotArchived);
  }
  return const ArchiveResourcePlan(ArchiveClassification.unsupportedResourceSet);
}

ArchiveBlockReason? archiveBlockReasonFor(ArchiveClassification classification) => switch (classification) {
  ArchiveClassification.photo || ArchiveClassification.livePhoto || ArchiveClassification.video => null,
  ArchiveClassification.notFound => ArchiveBlockReason.notFound,
  ArchiveClassification.hidden => ArchiveBlockReason.hidden,
  ArchiveClassification.noFullAccess => ArchiveBlockReason.noFullAccess,
  ArchiveClassification.editedOriginalNotArchived => ArchiveBlockReason.editedOriginalNotArchived,
  ArchiveClassification.unsupportedResourceSet => ArchiveBlockReason.unsupportedResourceSet,
  ArchiveClassification.sharedOrNotInLibrary => ArchiveBlockReason.sharedOrNotInLibrary,
};

Object? _canonicalValue(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((key) => key.toString()).toList()..sort();
    return {for (final key in keys) key: _canonicalValue(value[key])};
  }
  if (value is List) {
    return value.map(_canonicalValue).toList();
  }
  return value;
}

String canonicalArchiveJson(Object? value) => jsonEncode(_canonicalValue(value));

String _sha256Hex(String input) => sha256.convert(utf8.encode(input)).toString();

String archiveManifestFingerprint(PlatformResourceManifest manifest) {
  final lines = manifest.resources.map((r) => '${r.kind}|${r.uti}|${r.originalFilename}').toList()..sort();
  return _sha256Hex(lines.join('\n'));
}

String? _doubleText(double? value) => value?.toString();

String? _isoFromMs(int? ms) =>
    ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();

List<PlatformArchiveAlbum> _sortedAlbums(PlatformResourceManifest manifest) =>
    [...manifest.albums]..sort((a, b) => a.id.compareTo(b.id));

Map<String, Object?> _photosFields(PlatformResourceManifest manifest) => {
  'mediaType': manifest.mediaType,
  'mediaSubtypes': manifest.mediaSubtypes,
  'playbackStyle': manifest.playbackStyle,
  'pixelWidth': manifest.pixelWidth,
  'pixelHeight': manifest.pixelHeight,
  'durationMs': manifest.durationMs,
  'sourceType': manifest.sourceType,
  'burstIdentifier': manifest.burstIdentifier,
  'representsBurst': manifest.representsBurst,
  'isHidden': manifest.isHidden,
  'creationDate': _isoFromMs(manifest.creationDateMs),
  'modificationDate': _isoFromMs(manifest.modificationDateMs),
  'latitude': _doubleText(manifest.latitude),
  'longitude': _doubleText(manifest.longitude),
  'altitude': _doubleText(manifest.altitude),
  'horizontalAccuracy': _doubleText(manifest.horizontalAccuracy),
  'isFavorite': manifest.isFavorite,
};

String archivePhotosSnapshotFingerprint(PlatformResourceManifest manifest) => _sha256Hex(
  canonicalArchiveJson({
    'found': manifest.found,
    'photos': _photosFields(manifest),
    'albums': [
      for (final album in _sortedAlbums(manifest))
        {'id': album.id, 'name': album.name, 'kind': album.kind, 'isShared': album.isShared},
    ],
    'manifestFingerprint': archiveManifestFingerprint(manifest),
  }),
);

Object? _withoutNulls(Object? value) {
  if (value is Map) {
    return {
      for (final entry in value.entries)
        if (entry.value != null) entry.key.toString(): _withoutNulls(entry.value),
    };
  }
  if (value is List) {
    return value.map(_withoutNulls).toList();
  }
  return value;
}

class ArchiveSealedResource {
  final String kind;
  final ArchiveDigest digest;

  const ArchiveSealedResource({required this.kind, required this.digest});
}

class ArchiveSealInfo {
  final String operationId;
  final String batchId;
  final DateTime sealedAt;
  final List<ArchiveSealedResource> resources;

  const ArchiveSealInfo({
    required this.operationId,
    required this.batchId,
    required this.sealedAt,
    required this.resources,
  });
}

class ArchiveSnapshotInput {
  final String sourceScopeId;
  final String localId;
  final String? cloudId;
  final PlatformResourceManifest manifest;
  final ArchiveResourcePlan plan;
  final String? remoteId;
  final String? motionRemoteId;
  final bool archiveSelected;
  final DateTime? archiveSelectedAt;
  final Map<String, String> archiveAlbumRemoteIds;

  const ArchiveSnapshotInput({
    required this.sourceScopeId,
    required this.localId,
    this.cloudId,
    required this.manifest,
    required this.plan,
    this.remoteId,
    this.motionRemoteId,
    required this.archiveSelected,
    this.archiveSelectedAt,
    required this.archiveAlbumRemoteIds,
  });
}

String _resourceRole(String kind, ArchiveResourcePlan plan) {
  if (kind == plan.primaryKind) {
    return 'primary';
  }
  if (kind == plan.pairedVideoKind) {
    return 'pairedVideo';
  }
  return 'other';
}

String _editState(ArchiveClassification classification) => switch (classification) {
  ArchiveClassification.photo || ArchiveClassification.livePhoto || ArchiveClassification.video => 'unedited',
  ArchiveClassification.editedOriginalNotArchived => 'edited',
  _ => 'unknown',
};

Map<String, Object?> archiveSnapshotContent(ArchiveSnapshotInput input, {ArchiveSealInfo? seal}) {
  final manifest = input.manifest;
  final sealedDigests = {
    for (final resource in seal?.resources ?? const <ArchiveSealedResource>[]) resource.kind: resource.digest,
  };
  final content = <String, Object?>{
    'schemaVersion': kArchiveSnapshotSchemaVersion,
    'state': seal == null ? 'provisional' : 'sealed',
    'source': {'sourceScopeId': input.sourceScopeId, 'localId': input.localId, 'cloudId': input.cloudId},
    'asset': {
      'mediaType': manifest.mediaType,
      'mediaSubtypes': manifest.mediaSubtypes,
      'playbackStyle': manifest.playbackStyle,
      'pixelWidth': manifest.pixelWidth,
      'pixelHeight': manifest.pixelHeight,
      'durationMs': manifest.durationMs,
      'sourceType': manifest.sourceType,
      'burstIdentifier': manifest.burstIdentifier,
      'representsBurst': manifest.representsBurst,
      'isHidden': manifest.isHidden,
    },
    'time': {
      'creationDate': _isoFromMs(manifest.creationDateMs),
      'modificationDate': _isoFromMs(manifest.modificationDateMs),
    },
    'location': {
      'latitude': _doubleText(manifest.latitude),
      'longitude': _doubleText(manifest.longitude),
      'altitude': _doubleText(manifest.altitude),
      'horizontalAccuracy': _doubleText(manifest.horizontalAccuracy),
    },
    'photosFavorite': manifest.isFavorite,
    'archiveSelected': input.archiveSelected,
    'archiveSelectedAt': input.archiveSelectedAt?.toUtc().toIso8601String(),
    'edit': {'editState': _editState(input.plan.classification)},
    'resources': [
      for (final resource in [...manifest.resources]..sort((a, b) => a.kind.compareTo(b.kind)))
        {
          'kind': resource.kind,
          'uti': resource.uti,
          'originalFilename': resource.originalFilename,
          'role': _resourceRole(resource.kind, input.plan),
          'remoteId': switch (_resourceRole(resource.kind, input.plan)) {
            'primary' => input.remoteId,
            'pairedVideo' => input.motionRemoteId,
            _ => null,
          },
          if (sealedDigests[resource.kind] != null) ...{
            'byteCount': sealedDigests[resource.kind]!.byteCount,
            'sha1': sealedDigests[resource.kind]!.sha1,
          },
        },
    ],
    'albums': [
      for (final album in _sortedAlbums(manifest))
        {
          'albumLocalId': album.id,
          'name': album.name,
          'kind': album.kind,
          'archiveAlbum': input.archiveAlbumRemoteIds.containsKey(album.id),
          'remoteAlbumId': input.archiveAlbumRemoteIds[album.id],
        },
    ],
    'unsupported': kArchiveUnsupportedFields,
    if (seal != null)
      'sealed': {
        'sealedByOperationId': seal.operationId,
        'sealedBatchId': seal.batchId,
        'sealedAt': seal.sealedAt.toUtc().toIso8601String(),
        'photosSnapshotFingerprint': archivePhotosSnapshotFingerprint(manifest),
        'manifestFingerprint': archiveManifestFingerprint(manifest),
      },
  };
  return _withoutNulls(content)! as Map<String, Object?>;
}

String archiveSnapshotContentHash(Map<String, Object?> content) => _sha256Hex(canonicalArchiveJson(content));

Map<String, Object?> archiveSnapshotDocument(
  Map<String, Object?> content, {
  required int revision,
  required DateTime capturedAt,
  required String appVersion,
}) => {...content, 'revision': revision, 'capturedAt': capturedAt.toUtc().toIso8601String(), 'appVersion': appVersion};

bool archiveSnapshotMatches(Map<String, Object?>? actual, Map<String, Object?> expected) =>
    actual != null && canonicalArchiveJson(actual) == canonicalArchiveJson(expected);

ArchiveDeleteVerdict archiveDeleteVerdict(PlatformArchiveDeleteResult result, String localId) {
  if (!result.success) {
    final cancelledUntouched = result.error == 'USER_CANCELLED' && !result.absentAfter.contains(localId);
    return cancelledUntouched ? ArchiveDeleteVerdict.none : ArchiveDeleteVerdict.unknown;
  }
  final authUnchanged = result.authBefore == kArchiveAuthorized && result.authAfter == kArchiveAuthorized;
  if (authUnchanged && result.presentBefore.contains(localId) && result.absentAfter.contains(localId)) {
    return ArchiveDeleteVerdict.deleted;
  }
  return ArchiveDeleteVerdict.unknown;
}
