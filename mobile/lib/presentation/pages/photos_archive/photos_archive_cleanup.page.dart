import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/constants/enums.dart';
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_cleanup.service.dart';
import 'package:immich_mobile/extensions/build_context_extensions.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/infrastructure/repositories/photos_archive.repository.dart';
import 'package:immich_mobile/presentation/pages/photos_archive/photos_archive_labels.dart';
import 'package:immich_mobile/providers/infrastructure/photos_archive.provider.dart';
import 'package:immich_mobile/utils/bytes_units.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

const _kCutoffChoices = [30, 90, 180, 365, 0];

@RoutePage()
class PhotosArchiveCleanupPage extends ConsumerStatefulWidget {
  const PhotosArchiveCleanupPage({super.key});

  @override
  ConsumerState<PhotosArchiveCleanupPage> createState() => _PhotosArchiveCleanupPageState();
}

class _PhotosArchiveCleanupPageState extends ConsumerState<PhotosArchiveCleanupPage> {
  int _cutoffDays = 90;
  bool _keepFavorites = false;
  AssetKeepType _keepMediaType = AssetKeepType.none;
  Set<String> _keepAlbumIds = {};
  bool _busy = false;
  PhotosArchiveCleanupService? _runningService;
  ArchiveCleanupPreview? _preview;
  ArchiveCleanupProgress? _progress;
  ArchiveCleanupOutcome? _outcome;
  String? _error;

  ArchiveCleanupFilter get _filter => ArchiveCleanupFilter(
    cutoff: _cutoffDays == 0 ? DateTime.now() : DateTime.now().subtract(Duration(days: _cutoffDays)),
    keepMediaType: _keepMediaType,
    keepFavorites: _keepFavorites,
    keepAlbumIds: _keepAlbumIds,
  );

  bool get _operationRunning => _runningService != null;

  @override
  void dispose() {
    final service = _runningService;
    if (service != null) {
      unawaited(service.cancel());
    }
    unawaited(WakelockPlus.disable());
    super.dispose();
  }

  void _changeFilter(VoidCallback change) {
    setState(() {
      change();
      _preview = null;
      _outcome = null;
      _error = null;
    });
  }

  Future<void> _runPreview() async {
    final serviceFuture = ref.read(photosArchiveCleanupServiceProvider.future);
    setState(() {
      _busy = true;
      _preview = null;
      _outcome = null;
      _error = null;
    });
    try {
      final service = await serviceFuture;
      final preview = await service.preview(_filter);
      if (mounted) {
        setState(() => _preview = preview);
      }
    } catch (error) {
      if (mounted) {
        setState(() => _error = error.toString());
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<bool> _confirm(int count) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => _ConfirmCleanupDialog(count: count),
    );
    return confirmed == true;
  }

  Future<void> _start() async {
    final serviceFuture = ref.read(photosArchiveCleanupServiceProvider.future);
    final preview = _preview;
    if (preview == null || preview.estimatedEligible.isEmpty) {
      return;
    }
    final count = preview.estimatedEligible.length;
    if (!await _confirm(count) || !mounted) {
      return;
    }
    setState(() {
      _busy = true;
      _progress = null;
      _outcome = null;
      _error = null;
    });
    unawaited(WakelockPlus.enable());
    try {
      if (!identical(_preview, preview)) {
        return;
      }
      final service = await serviceFuture;
      final operation = await service.start(localIds: preview.estimatedEligible, confirmedCount: count);
      if (!mounted) {
        await service.cancel();
        return;
      }
      setState(() => _runningService = service);
      final outcome = await service.run(
        operation,
        onProgress: (progress) {
          if (mounted) {
            setState(() => _progress = progress);
          }
        },
      );
      if (mounted) {
        setState(() {
          _outcome = outcome;
          _preview = null;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() => _error = error.toString());
      }
    } finally {
      unawaited(WakelockPlus.disable());
      if (mounted) {
        ref.invalidate(photosArchiveStatusProvider);
        setState(() {
          _busy = false;
          _runningService = null;
        });
      }
    }
  }

  Future<void> _cancel() async {
    await _runningService?.cancel();
  }

  String _cutoffLabel(int days) =>
      days == 0 ? context.t.photos_archive_cleanup_all_items : context.t.photos_archive_cleanup_older_than(count: days);

  @override
  Widget build(BuildContext context) {
    final preview = _preview;
    final progress = _progress;
    final outcome = _outcome;
    final running = _busy && progress != null;
    final albums = ref.watch(photosArchiveLocalAlbumsProvider).valueOrNull ?? const <ArchiveLocalAlbum>[];
    return PopScope(
      canPop: !_operationRunning,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          unawaited(_cancel());
        }
      },
      child: Scaffold(
        appBar: AppBar(title: Text(context.t.photos_archive_verified_cleanup)),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(context.t.photos_archive_verified_cleanup_description),
            const SizedBox(height: 16),
            DropdownButtonFormField<int>(
              initialValue: _cutoffDays,
              decoration: InputDecoration(labelText: context.t.photos_archive_cleanup_cutoff),
              items: [
                for (final days in _kCutoffChoices) DropdownMenuItem(value: days, child: Text(_cutoffLabel(days))),
              ],
              onChanged: _busy ? null : (value) => _changeFilter(() => _cutoffDays = value ?? _cutoffDays),
            ),
            DropdownButtonFormField<AssetKeepType>(
              initialValue: _keepMediaType,
              decoration: InputDecoration(labelText: context.t.photos_archive_cleanup_media_type),
              items: [
                DropdownMenuItem(value: AssetKeepType.none, child: Text(context.t.photos_archive_cleanup_media_all)),
                DropdownMenuItem(
                  value: AssetKeepType.videosOnly,
                  child: Text(context.t.photos_archive_cleanup_media_photos),
                ),
                DropdownMenuItem(
                  value: AssetKeepType.photosOnly,
                  child: Text(context.t.photos_archive_cleanup_media_videos),
                ),
              ],
              onChanged: _busy ? null : (value) => _changeFilter(() => _keepMediaType = value ?? _keepMediaType),
            ),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              value: _keepFavorites,
              title: Text(context.t.photos_archive_cleanup_keep_favorites),
              onChanged: _busy ? null : (value) => _changeFilter(() => _keepFavorites = value),
            ),
            if (albums.isNotEmpty) ...[
              Text(context.t.photos_archive_cleanup_keep_albums),
              Wrap(
                spacing: 8,
                children: [
                  for (final album in albums)
                    FilterChip(
                      label: Text(album.name),
                      selected: _keepAlbumIds.contains(album.id),
                      onSelected: _busy
                          ? null
                          : (selected) => _changeFilter(
                              () => _keepAlbumIds = selected
                                  ? {..._keepAlbumIds, album.id}
                                  : ({..._keepAlbumIds}..remove(album.id)),
                            ),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: _busy ? null : () => unawaited(_runPreview()),
              child: Text(context.t.photos_archive_cleanup_preview),
            ),
            if (_busy && progress == null) const Padding(padding: EdgeInsets.all(16), child: LinearProgressIndicator()),
            if (preview != null) ..._previewSection(context, preview),
            if (running) ..._progressSection(context, progress),
            if (outcome != null) ..._outcomeSection(context, outcome),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Text(_error!, style: TextStyle(color: context.colorScheme.error)),
              ),
          ],
        ),
      ),
    );
  }

  List<Widget> _previewSection(BuildContext context, ArchiveCleanupPreview preview) {
    if (preview.stopReason != null) {
      return [
        const SizedBox(height: 16),
        Text(context.t.photos_archive_cleanup_stopped(reason: archiveStopReasonLabel(context.t, preview.stopReason!))),
      ];
    }
    return [
      const SizedBox(height: 16),
      Text(context.t.photos_archive_cleanup_index_matched(count: preview.indexMatched)),
      Text(context.t.photos_archive_cleanup_estimate(count: preview.estimatedEligible.length)),
      for (final entry in preview.blockedCounts.entries)
        ListTile(
          dense: true,
          title: Text(archiveBlockReasonLabel(context.t, entry.key)),
          trailing: Text('${entry.value}'),
        ),
      const SizedBox(height: 8),
      FilledButton(
        onPressed: preview.estimatedEligible.isEmpty || _busy ? null : () => unawaited(_start()),
        child: Text(context.t.photos_archive_cleanup_start),
      ),
    ];
  }

  List<Widget> _progressSection(BuildContext context, ArchiveCleanupProgress progress) => [
    const SizedBox(height: 16),
    Text(
      context.t.photos_archive_cleanup_running(index: progress.batch, count: progress.completed, total: progress.total),
    ),
    LinearProgressIndicator(value: progress.total == 0 ? null : progress.completed / progress.total),
    Text(context.t.photos_archive_cleanup_bytes(bytes: formatBytes(progress.bytes), attempt: progress.attempt)),
    TextButton(onPressed: () => unawaited(_cancel()), child: Text(context.t.cancel)),
  ];

  List<Widget> _outcomeSection(BuildContext context, ArchiveCleanupOutcome outcome) {
    final skippedByReason = <ArchiveBlockReason, int>{};
    for (final reason in outcome.skipped.values) {
      skippedByReason[reason] = (skippedByReason[reason] ?? 0) + 1;
    }
    return [
      const SizedBox(height: 16),
      Text(
        context.t.photos_archive_cleanup_result(
          count: outcome.deleted.length,
          skipped: outcome.skipped.length,
          unknown: outcome.unknown.length,
        ),
      ),
      if (outcome.unknown.isNotEmpty) Text(context.t.photos_archive_cleanup_unknown_hint),
      if (outcome.pausedByUser) Text(context.t.photos_archive_cleanup_paused),
      if (outcome.stopReason != null) Text(context.t.photos_archive_cleanup_stopped(reason: outcome.stopReason!)),
      for (final entry in skippedByReason.entries)
        ListTile(
          dense: true,
          title: Text(archiveBlockReasonLabel(context.t, entry.key)),
          trailing: Text('${entry.value}'),
        ),
    ];
  }
}

class _ConfirmCleanupDialog extends StatefulWidget {
  final int count;

  const _ConfirmCleanupDialog({required this.count});

  @override
  State<_ConfirmCleanupDialog> createState() => _ConfirmCleanupDialogState();
}

class _ConfirmCleanupDialogState extends State<_ConfirmCleanupDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  bool get _matches => _controller.text == '${widget.count}';

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(context.t.photos_archive_cleanup_confirm_title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(context.t.photos_archive_cleanup_confirm_icloud(count: widget.count)),
            const SizedBox(height: 8),
            Text(context.t.photos_archive_cleanup_confirm_recently_deleted),
            const SizedBox(height: 8),
            Text(context.t.photos_archive_cleanup_confirm_server),
            const SizedBox(height: 8),
            Text(context.t.photos_archive_not_kept),
            const SizedBox(height: 8),
            Text(context.t.photos_archive_cleanup_confirm_verify),
            const SizedBox(height: 16),
            TextField(
              controller: _controller,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: InputDecoration(
                labelText: context.t.photos_archive_cleanup_confirm_type(count: widget.count),
              ),
              onChanged: (_) => setState(() {}),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(context.t.cancel)),
        TextButton(
          onPressed: _matches ? () => Navigator.of(context).pop(true) : null,
          child: Text(context.t.photos_archive_cleanup_start),
        ),
      ],
    );
  }
}
