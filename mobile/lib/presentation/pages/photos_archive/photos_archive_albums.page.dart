import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/providers/infrastructure/photos_archive.provider.dart';

@RoutePage()
class PhotosArchiveAlbumsPage extends ConsumerWidget {
  const PhotosArchiveAlbumsPage({super.key});

  Future<ArchiveScope?> _scope(WidgetRef ref) async {
    final nativeApi = ref.read(photosArchiveNativeApiProvider);
    final scopeService = ref.read(photosArchiveScopeServiceProvider);
    final authorization = await nativeApi.getAuthorizationStatus();
    return scopeService.resolve(authorization: authorization);
  }

  Future<void> _toggle(WidgetRef ref, PhotosArchiveAlbumOption option, bool selected) async {
    final repository = ref.read(photosArchiveRepositoryProvider);
    final refreshOptions = ref.invalidate;
    final scope = await _scope(ref);
    if (scope == null) {
      return;
    }
    final record =
        option.record ??
        ArchiveAlbumRecord(
          sourceScopeId: scope.sourceScopeId,
          albumLocalId: option.album.id,
          serverProfileId: scope.profileId,
          selected: selected,
          lastLocalName: option.album.name,
        );
    await repository.upsertAlbum(record.copyWith(selected: selected));
    refreshOptions(photosArchiveAlbumOptionsProvider);
  }

  Future<void> _recreate(WidgetRef ref, PhotosArchiveAlbumOption option) async {
    final record = option.record;
    if (record == null) {
      return;
    }
    await ref
        .read(photosArchiveRepositoryProvider)
        .upsertAlbum(
          ArchiveAlbumRecord(
            sourceScopeId: record.sourceScopeId,
            albumLocalId: record.albumLocalId,
            serverProfileId: record.serverProfileId,
            selected: true,
            lastLocalName: record.lastLocalName,
          ),
        );
    ref.invalidate(photosArchiveAlbumOptionsProvider);
  }

  String? _stateLabel(BuildContext context, ArchiveAlbumRecord? record) => switch (record?.state) {
    ArchiveAlbumState.remoteMissing => context.t.photos_archive_album_remote_missing,
    ArchiveAlbumState.localDeleted => context.t.photos_archive_album_local_deleted,
    _ => null,
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final options = ref.watch(photosArchiveAlbumOptionsProvider);
    return Scaffold(
      appBar: AppBar(title: Text(context.t.photos_archive_albums)),
      body: options.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => Center(child: Text(error.toString())),
        data: (items) => ListView(
          children: [
            Padding(padding: const EdgeInsets.all(16), child: Text(context.t.photos_archive_albums_description)),
            for (final option in items)
              CheckboxListTile(
                value: option.selected,
                title: Text(option.album.name),
                subtitle: _stateLabel(context, option.record) == null
                    ? null
                    : Text(_stateLabel(context, option.record)!),
                secondary: option.record?.state == ArchiveAlbumState.remoteMissing
                    ? TextButton(
                        onPressed: () => unawaited(_recreate(ref, option)),
                        child: Text(context.t.photos_archive_album_recreate),
                      )
                    : null,
                onChanged: (value) => unawaited(_toggle(ref, option, value ?? false)),
              ),
          ],
        ),
      ),
    );
  }
}
