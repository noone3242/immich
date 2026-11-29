import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/platform/photos_archive_api.g.dart',
    swiftOut: 'ios/Runner/Sync/Archive/PhotosArchiveApi.g.swift',
    swiftOptions: SwiftOptions(includeErrorClass: false),
    dartOptions: DartOptions(),
    dartPackageName: 'immich_mobile',
  ),
)
class PlatformArchiveResource {
  final String kind;
  final String uti;
  final String originalFilename;
  final bool? isCurrentHint;

  const PlatformArchiveResource({
    required this.kind,
    required this.uti,
    required this.originalFilename,
    this.isCurrentHint,
  });
}

class PlatformArchiveAlbum {
  final String id;
  final String name;
  final String kind;
  final bool isShared;

  const PlatformArchiveAlbum({required this.id, required this.name, required this.kind, required this.isShared});
}

class PlatformResourceManifest {
  final String assetId;
  final bool found;
  final String? error;
  final int mediaType;
  final int mediaSubtypes;
  final int playbackStyle;
  final bool isHidden;
  final int pixelWidth;
  final int pixelHeight;
  final int durationMs;
  final int? creationDateMs;
  final int? modificationDateMs;
  final double? latitude;
  final double? longitude;
  final double? altitude;
  final double? horizontalAccuracy;
  final bool isFavorite;
  final int sourceType;
  final String? burstIdentifier;
  final bool representsBurst;
  final List<PlatformArchiveResource> resources;
  final List<PlatformArchiveAlbum> albums;
  final String authorization;

  const PlatformResourceManifest({
    required this.assetId,
    required this.found,
    this.error,
    this.mediaType = 0,
    this.mediaSubtypes = 0,
    this.playbackStyle = 0,
    this.isHidden = false,
    this.pixelWidth = 0,
    this.pixelHeight = 0,
    this.durationMs = 0,
    this.creationDateMs,
    this.modificationDateMs,
    this.latitude,
    this.longitude,
    this.altitude,
    this.horizontalAccuracy,
    this.isFavorite = false,
    this.sourceType = 0,
    this.burstIdentifier,
    this.representsBurst = false,
    this.resources = const [],
    this.albums = const [],
    required this.authorization,
  });
}

class PlatformResourceHash {
  final String assetId;
  final String kind;
  final String? sha1;
  final int byteCount;
  final String? errorCode;
  final String? error;

  const PlatformResourceHash({
    required this.assetId,
    required this.kind,
    this.sha1,
    this.byteCount = 0,
    this.errorCode,
    this.error,
  });
}

class PlatformArchiveDeleteResult {
  final List<String> requested;
  final List<String> changedBefore;
  final List<String> presentBefore;
  final bool success;
  final String? error;
  final List<String> absentAfter;
  final String authBefore;
  final String authAfter;

  const PlatformArchiveDeleteResult({
    required this.requested,
    required this.changedBefore,
    required this.presentBefore,
    required this.success,
    this.error,
    required this.absentAfter,
    required this.authBefore,
    required this.authAfter,
  });
}

@HostApi()
abstract class PhotosArchiveApi {
  String getAuthorizationStatus();

  @async
  List<PlatformResourceManifest> getResourceManifests(List<String> assetIds);

  @async
  PlatformResourceHash hashResource(String assetId, String kind, bool allowNetworkAccess);

  void cancelHash();

  @async
  PlatformArchiveDeleteResult deleteAssets(List<String> assetIds, Map<String, int> expectedModificationMs);

  int createUncachedSession();
}
