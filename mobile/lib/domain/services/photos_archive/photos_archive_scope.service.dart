import 'dart:async';

import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/utils/photos_archive.utils.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/photos_archive.repository.dart';
import 'package:uuid/uuid.dart';

typedef ArchiveEndpointAliases = List<String> Function();

Future<void> bumpPhotosArchiveScopeGeneration() =>
    Store.put(StoreKey.photosArchiveScopeGeneration, Store.get(StoreKey.photosArchiveScopeGeneration, 0) + 1);

class ArchiveTaskGuard {
  final ArchiveScope scope;
  final Completer<void> cancellation;

  ArchiveTaskGuard(this.scope, {Completer<void>? cancellation}) : cancellation = cancellation ?? Completer<void>();

  bool get isCancelled => cancellation.isCompleted;

  void cancel() {
    if (!cancellation.isCompleted) {
      cancellation.complete();
    }
  }

  void check() {
    if (cancellation.isCompleted) {
      throw const ArchiveScopeChangedException('cancelled');
    }
    if (!Store.get(StoreKey.photosArchiveEnabled, false)) {
      throw const ArchiveScopeChangedException('archive mode disabled');
    }
    if (Store.get(StoreKey.photosArchiveScopeGeneration, 0) != scope.generation) {
      throw const ArchiveScopeChangedException('scope generation changed');
    }
    if (Store.tryGet(StoreKey.photosArchiveActiveProfileId) != scope.profileId) {
      throw const ArchiveScopeChangedException('server profile changed');
    }
    if (Store.tryGet(StoreKey.currentUser)?.id != scope.userId) {
      throw const ArchiveScopeChangedException('user changed');
    }
    final endpoint = Store.tryGet(StoreKey.serverEndpoint);
    if (endpoint == null || !scope.endpointAliases.contains(endpoint)) {
      throw const ArchiveScopeChangedException('endpoint left the profile alias set');
    }
  }
}

class PhotosArchiveScopeService {
  final PhotosArchiveRepository _repository;
  final ArchiveEndpointAliases _endpointAliases;

  const PhotosArchiveScopeService(this._repository, this._endpointAliases);

  bool get isEnabled => Store.get(StoreKey.photosArchiveEnabled, false);

  int get generation => Store.get(StoreKey.photosArchiveScopeGeneration, 0);

  Future<void> setEnabled(bool enabled) async {
    await Store.put(StoreKey.photosArchiveEnabled, enabled);
    await bumpPhotosArchiveScopeGeneration();
  }

  Future<void> invalidate() async {
    await bumpPhotosArchiveScopeGeneration();
    await _repository.abandonRunningOperations();
  }

  Future<void> resetLibraryEpoch() async {
    await Store.put(StoreKey.photosArchiveLibraryEpoch, const Uuid().v4());
    await bumpPhotosArchiveScopeGeneration();
  }

  Future<ArchiveScope?> resolve({required String authorization}) async {
    final user = Store.tryGet(StoreKey.currentUser);
    final loginUrl = Store.tryGet(StoreKey.serverUrl);
    final endpoint = Store.tryGet(StoreKey.serverEndpoint);
    final deviceId = Store.tryGet(StoreKey.deviceId);
    if (user == null || loginUrl == null || endpoint == null || deviceId == null) {
      return null;
    }

    final canonicalLogin = canonicalizeArchiveUrl(loginUrl);
    final currentAliases = {endpoint, ..._endpointAliases().where((url) => url.isNotEmpty)};

    var profile = await _repository.getActiveProfile();
    if (profile == null || profile.loginUrl != canonicalLogin || profile.userId != user.id) {
      profile = await _repository.createActiveProfile(
        loginUrl: canonicalLogin,
        userId: user.id,
        aliases: currentAliases,
      );
      await bumpPhotosArchiveScopeGeneration();
    } else if (!profile.endpointAliases.containsAll(currentAliases)) {
      final merged = {...profile.endpointAliases, ...currentAliases};
      await _repository.updateProfileAliases(profile.profileId, merged);
      profile = ArchiveServerProfile(
        profileId: profile.profileId,
        loginUrl: profile.loginUrl,
        userId: profile.userId,
        endpointAliases: merged,
        active: true,
      );
    }
    if (Store.tryGet(StoreKey.photosArchiveActiveProfileId) != profile.profileId) {
      await Store.put(StoreKey.photosArchiveActiveProfileId, profile.profileId);
    }

    final lastAuthorization = Store.tryGet(StoreKey.photosArchiveLastAuthorization);
    if (lastAuthorization != authorization) {
      await Store.put(StoreKey.photosArchiveLastAuthorization, authorization);
      if (lastAuthorization != null) {
        await bumpPhotosArchiveScopeGeneration();
      }
    }

    var epoch = Store.tryGet(StoreKey.photosArchiveLibraryEpoch);
    if (epoch == null) {
      epoch = const Uuid().v4();
      await Store.put(StoreKey.photosArchiveLibraryEpoch, epoch);
    }

    return ArchiveScope(
      profileId: profile.profileId,
      userId: user.id,
      deviceId: deviceId,
      sourceScopeId: archiveSourceScopeId(
        profileId: profile.profileId,
        userId: user.id,
        deviceId: deviceId,
        libraryEpoch: epoch,
      ),
      generation: generation,
      endpoint: endpoint,
      endpointAliases: profile.endpointAliases,
    );
  }
}
