import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_cleanup.service.dart';
import 'package:immich_mobile/domain/services/photos_archive/photos_archive_scope.service.dart';
import 'package:immich_mobile/infrastructure/repositories/photos_archive.repository.dart';
import 'package:immich_mobile/presentation/pages/photos_archive/photos_archive_cleanup.page.dart';
import 'package:immich_mobile/providers/infrastructure/photos_archive.provider.dart';

import '../../unit/presentation/presentation_context.dart';

const _scope = ArchiveScope(
  profileId: 'profile',
  userId: 'user',
  deviceId: 'device',
  sourceScopeId: 'scope',
  generation: 0,
  endpoint: 'https://nas.local/api',
  endpointAliases: {'https://nas.local/api'},
);

class _FakeCleanupService implements PhotosArchiveCleanupService {
  final List<ArchiveCleanupFilter> previews = [];
  final List<List<String>> starts = [];
  int cancels = 0;
  Completer<ArchiveCleanupOutcome>? runCompleter;

  @override
  bool get isRunning => runCompleter != null;

  @override
  void onAppPaused() {}

  @override
  void onAppResumed() {}

  @override
  Future<void> cancel() async => cancels++;

  @override
  Future<ArchiveCleanupPreview> preview(ArchiveCleanupFilter filter) async {
    previews.add(filter);
    final eligible = [
      if (!filter.keepFavorites) 'favorite',
      if (!filter.keepAlbumIds.contains('album-trip')) 'in-trip',
      'plain',
    ];
    return ArchiveCleanupPreview(estimatedEligible: eligible, indexMatched: eligible.length);
  }

  @override
  Future<ArchiveCleanupOperation> start({required List<String> localIds, required int confirmedCount}) async {
    starts.add(localIds);
    return ArchiveCleanupOperation(operationId: 'op', guard: ArchiveTaskGuard(_scope), localIds: localIds);
  }

  @override
  Future<ArchiveCleanupOutcome> run(
    ArchiveCleanupOperation operation, {
    void Function(ArchiveCleanupProgress progress)? onProgress,
  }) {
    onProgress?.call(const ArchiveCleanupProgress(batch: 1, completed: 0, total: 1));
    return (runCompleter = Completer<ArchiveCleanupOutcome>()).future;
  }
}

void main() {
  late PresentationContext context;
  late _FakeCleanupService service;

  setUp(() async {
    context = await PresentationContext.create();
    service = _FakeCleanupService();
  });

  tearDown(() async {
    await context.dispose();
  });

  Future<void> pumpPage(WidgetTester tester) => tester.pumpTestWidget(
    context,
    Builder(
      builder: (innerContext) => TextButton(
        onPressed: () =>
            Navigator.of(innerContext).push(MaterialPageRoute<void>(builder: (_) => const PhotosArchiveCleanupPage())),
        child: const Text('open'),
      ),
    ),
    overrides: [
      photosArchiveCleanupServiceProvider.overrideWith((ref) async => service),
      photosArchiveLocalAlbumsProvider.overrideWith(
        (ref) async => const [ArchiveLocalAlbum(id: 'album-trip', name: 'Trip', isIosSharedAlbum: false)],
      ),
    ],
  );

  Future<void> open(WidgetTester tester) async {
    await pumpPage(tester);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  Future<void> tapText(WidgetTester tester, String text) async {
    await tester.ensureVisible(find.text(text));
    await tester.tap(find.text(text));
    await tester.pumpAndSettle();
  }

  Future<void> confirmCount(WidgetTester tester, int count) async {
    await tester.enterText(find.byType(TextField), '$count');
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Verify and clean up')));
    await tester.pump();
  }

  testWidgets('changing a filter discards the preview so a stale preview cannot start a cleanup', (tester) async {
    await open(tester);
    await tapText(tester, 'Preview');
    expect(find.text('Verify and clean up'), findsOneWidget);

    await tester.ensureVisible(find.byType(Switch));
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    expect(find.text('Verify and clean up'), findsNothing);

    await tapText(tester, 'Preview');
    await tapText(tester, 'Verify and clean up');
    await confirmCount(tester, 2);

    expect(service.starts, [
      ['in-trip', 'plain'],
    ]);
    expect(service.previews.last.keepFavorites, isTrue);
    service.runCompleter!.complete(const ArchiveCleanupOutcome(deleted: [], unknown: [], skipped: {}));
    await tester.pumpAndSettle();
  });

  testWidgets('kept albums are passed to the preview and changing them discards the preview', (tester) async {
    await open(tester);
    await tapText(tester, 'Preview');
    expect(find.text('Verify and clean up'), findsOneWidget);

    await tapText(tester, 'Trip');

    expect(find.text('Verify and clean up'), findsNothing);
    await tapText(tester, 'Preview');
    expect(service.previews.last.keepAlbumIds, {'album-trip'});
  });

  testWidgets('leaving during a cleanup cancels it instead of letting it continue off screen', (tester) async {
    await open(tester);
    await tapText(tester, 'Preview');
    await tapText(tester, 'Verify and clean up');
    await confirmCount(tester, 3);
    await tester.pump();

    await tester.binding.handlePopRoute();
    await tester.pump();

    expect(service.cancels, 1);
    expect(find.byType(PhotosArchiveCleanupPage), findsOneWidget);

    service.runCompleter!.complete(const ArchiveCleanupOutcome(deleted: [], unknown: [], skipped: {}));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(PhotosArchiveCleanupPage), findsNothing);
  });

  testWidgets('disposing the page during a cleanup cancels it', (tester) async {
    await open(tester);
    await tapText(tester, 'Preview');
    await tapText(tester, 'Verify and clean up');
    await confirmCount(tester, 3);
    await tester.pump();

    await tester.pumpWidget(const SizedBox());

    expect(service.cancels, 1);
  });

  testWidgets('confirming after the page was removed does not start a cleanup', (tester) async {
    await open(tester);
    await tapText(tester, 'Preview');
    await tapText(tester, 'Verify and clean up');
    expect(find.byType(AlertDialog), findsOneWidget);

    final pageElement = tester.element(find.byType(PhotosArchiveCleanupPage, skipOffstage: false));
    final navigator = Navigator.of(pageElement);
    final pageRoute = ModalRoute.of(pageElement)!;
    navigator.removeRoute(pageRoute);
    await tester.pump();
    expect(find.byType(PhotosArchiveCleanupPage, skipOffstage: false), findsNothing);
    expect(find.byType(AlertDialog), findsOneWidget);

    navigator.pop(true);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(service.starts, isEmpty);
  });
}
