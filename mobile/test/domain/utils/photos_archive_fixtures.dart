import 'package:immich_mobile/platform/photos_archive_api.g.dart';

PlatformResourceManifest archiveManifest(
  List<String> kinds, {
  String assetId = 'local-1',
  bool found = true,
  bool hidden = false,
  bool favorite = false,
  double? latitude = 52.5,
  String authorization = 'authorized',
  List<PlatformArchiveAlbum> albums = const [],
  int sourceType = 1,
  int modificationDateMs = 1700000005456,
}) => PlatformResourceManifest(
  assetId: assetId,
  found: found,
  mediaType: 1,
  mediaSubtypes: 0,
  playbackStyle: 1,
  isHidden: hidden,
  pixelWidth: 4032,
  pixelHeight: 3024,
  durationMs: 0,
  creationDateMs: 1700000000123,
  modificationDateMs: modificationDateMs,
  latitude: latitude,
  longitude: 13.4,
  altitude: 34.5,
  horizontalAccuracy: 5.0,
  isFavorite: favorite,
  sourceType: sourceType,
  representsBurst: false,
  resources: [
    for (final kind in kinds)
      PlatformArchiveResource(kind: kind, uti: 'public.$kind', originalFilename: 'IMG_$assetId.$kind'),
  ],
  albums: albums,
  authorization: authorization,
);
