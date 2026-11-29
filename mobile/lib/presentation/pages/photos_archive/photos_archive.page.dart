import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/extensions/build_context_extensions.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/presentation/pages/photos_archive/photos_archive_labels.dart';
import 'package:immich_mobile/providers/infrastructure/photos_archive.provider.dart';
import 'package:immich_mobile/routing/router.dart';
import 'package:immich_ui/immich_ui.dart';

@RoutePage()
class PhotosArchivePage extends ConsumerStatefulWidget {
  const PhotosArchivePage({super.key});

  @override
  ConsumerState<PhotosArchivePage> createState() => _PhotosArchivePageState();
}

class _PhotosArchivePageState extends ConsumerState<PhotosArchivePage> {
  final _syncFavorites = ValueNotifier(Store.get(StoreKey.photosArchiveSyncFavorites, true));
  final _allowICloud = ValueNotifier(Store.get(StoreKey.photosArchiveAllowICloudDownload, false));
  bool _syncing = false;
  String? _lastResult;

  @override
  void dispose() {
    _syncFavorites.dispose();
    _allowICloud.dispose();
    super.dispose();
  }

  Future<void> _setEnabled(bool enabled, PhotosArchiveStatus status) async {
    if (enabled) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(dialogContext.t.photos_archive_enable),
          content: Text(
            [
              dialogContext.t.photos_archive_enable_description,
              if (_syncFavorites.value)
                dialogContext.t.photos_archive_first_enable_favorites(count: status.localFavorites),
              dialogContext.t.photos_archive_favorites_note,
            ].join('\n\n'),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text(dialogContext.t.cancel)),
            TextButton(onPressed: () => Navigator.of(dialogContext).pop(true), child: Text(dialogContext.t.ok)),
          ],
        ),
      );
      if (confirmed != true) {
        return;
      }
    } else {
      ref.read(photosArchiveQueueServiceProvider).valueOrNull?.pause();
      await ref.read(photosArchiveCleanupServiceProvider).valueOrNull?.cancel();
    }
    await ref.read(photosArchiveScopeServiceProvider).setEnabled(enabled);
    ref.invalidate(photosArchiveStatusProvider);
  }

  Future<void> _syncNow() async {
    setState(() => _syncing = true);
    try {
      final queue = await ref.read(photosArchiveQueueServiceProvider.future);
      final result = await queue.reconcile();
      if (!mounted) {
        return;
      }
      setState(() {
        _lastResult = result.ran
            ? context.t.photos_archive_sync_result(
                count: result.synced,
                total: result.processed,
                blocked: result.blocked,
              )
            : context.t.photos_archive_sync_skipped(reason: result.skippedReason ?? '');
      });
    } catch (error) {
      if (mounted) {
        setState(() => _lastResult = error.toString());
      }
    } finally {
      if (mounted) {
        setState(() => _syncing = false);
      }
      ref.invalidate(photosArchiveStatusProvider);
    }
  }

  @override
  Widget build(BuildContext context) {
    final statusAsync = ref.watch(photosArchiveStatusProvider);
    return Scaffold(
      appBar: AppBar(title: Text(context.t.photos_archive_title)),
      body: statusAsync.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => Center(child: Text(error.toString())),
        data: (status) => ListView(
          padding: const EdgeInsets.only(bottom: 60, top: 8),
          children: [
            SettingsSwitchListTile(
              valueNotifier: ValueNotifier(status.enabled),
              title: context.t.photos_archive_enable,
              subtitle: status.serverSupported
                  ? context.t.photos_archive_enable_description
                  : context.t.photos_archive_server_unsupported,
              enabled: status.serverSupported || status.enabled,
              onChanged: (value) => unawaited(_setEnabled(value, status)),
            ),
            SettingsSwitchListTile(
              valueNotifier: _syncFavorites,
              title: context.t.photos_archive_sync_favorites,
              subtitle: context.t.photos_archive_sync_favorites_description,
              onChanged: (value) => unawaited(Store.put(StoreKey.photosArchiveSyncFavorites, value)),
            ),
            SettingsSwitchListTile(
              valueNotifier: _allowICloud,
              title: context.t.photos_archive_allow_icloud,
              subtitle: context.t.photos_archive_allow_icloud_description,
              onChanged: (value) => unawaited(Store.put(StoreKey.photosArchiveAllowICloudDownload, value)),
            ),
            if (status.enabled) ...[
              ListTile(
                leading: const Icon(Icons.photo_album_outlined),
                title: Text(context.t.photos_archive_albums),
                subtitle: Text(context.t.photos_archive_albums_description),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => context.pushRoute(const PhotosArchiveAlbumsRoute()),
              ),
              ListTile(
                leading: const Icon(Icons.verified_outlined),
                title: Text(context.t.photos_archive_verified_cleanup),
                subtitle: Text(context.t.photos_archive_verified_cleanup_description),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => context.pushRoute(const PhotosArchiveCleanupRoute()),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                child: FilledButton.icon(
                  onPressed: _syncing ? null : () => unawaited(_syncNow()),
                  icon: _syncing
                      ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.cloud_sync_outlined),
                  label: Text(context.t.photos_archive_sync_now),
                ),
              ),
              if (_lastResult != null)
                Padding(padding: const EdgeInsets.symmetric(horizontal: 20), child: Text(_lastResult!)),
              _StatusSection(status: status),
            ],
            Padding(
              padding: const EdgeInsets.all(20),
              child: Text(
                '${context.t.photos_archive_favorites_note}\n\n${context.t.photos_archive_not_kept}',
                style: context.textTheme.bodySmall,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StatusSection extends StatelessWidget {
  final PhotosArchiveStatus status;

  const _StatusSection({required this.status});

  @override
  Widget build(BuildContext context) {
    final rows = <(String, int)>[
      (context.t.photos_archive_status_synced, status.synced),
      (context.t.photos_archive_status_selected, status.archivePicks),
      (context.t.photos_archive_status_deleted, status.deleted),
      for (final entry in status.classifications.entries)
        (archiveClassificationLabel(context.t, entry.key), entry.value),
      for (final entry in status.blockReasons.entries)
        ('${context.t.photos_archive_status_blocked}: ${archiveBlockReasonLabel(context.t, entry.key)}', entry.value),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
          child: Text(context.t.photos_archive_status, style: context.textTheme.titleSmall),
        ),
        if (status.authorization != 'authorized')
          ListTile(
            dense: true,
            leading: const Icon(Icons.lock_outline),
            title: Text(archiveBlockReasonLabel(context.t, ArchiveBlockReason.noFullAccess)),
          ),
        for (final (label, value) in rows) ListTile(dense: true, title: Text(label), trailing: Text('$value')),
        for (final error in status.recentErrors)
          ListTile(
            dense: true,
            leading: const Icon(Icons.error_outline),
            title: Text(error, maxLines: 2, overflow: TextOverflow.ellipsis),
          ),
      ],
    );
  }
}
