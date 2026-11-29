import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/models/photos_archive/photos_archive.model.dart';
import 'package:immich_mobile/presentation/pages/asset_troubleshoot.page.dart';
import 'package:immich_mobile/providers/infrastructure/photos_archive.provider.dart';
import 'package:mocktail/mocktail.dart';

import '../../unit/factories/remote_asset_factory.dart';
import '../../unit/presentation/presentation_context.dart';

void main() {
  late PresentationContext context;

  setUp(() async {
    context = await PresentationContext.create();
  });

  tearDown(() async {
    await context.dispose();
  });

  testWidgets('a remote-only asset still shows each archived Photos source after local cleanup', (tester) async {
    final asset = RemoteAssetFactory.create();
    when(() => context.service.asset.service.watchExif(any())).thenAnswer((_) => Stream.value(null));
    when(() => context.service.asset.service.getLocalAssetsByChecksum(any())).thenAnswer((_) async => []);
    when(() => context.service.asset.service.getAllRemoteAssetDebugByChecksum(any())).thenAnswer((_) async => []);

    await tester.pumpTestWidget(
      context,
      AssetTroubleshootPage(asset: asset),
      overrides: [
        photosArchiveAssetSnapshotsProvider((localId: null, remoteId: asset.id)).overrideWith(
          (ref) async => const [
            PhotosArchiveSourceSnapshot(
              key: 'pa1.a',
              snapshot: {
                'state': 'sealed',
                'photosFavorite': true,
                'source': {'localId': 'local-a'},
                'albums': [
                  {'name': 'Trip'},
                ],
              },
              record: ArchiveAssetRecord(
                sourceScopeId: 'scope',
                localId: 'local-a',
                serverProfileId: 'profile',
                sourceAssetKey: 'a',
                deletionState: ArchiveDeletionState.deleted,
              ),
            ),
            PhotosArchiveSourceSnapshot(
              key: 'pa1.b',
              snapshot: {
                'state': 'provisional',
                'photosFavorite': false,
                'source': {'localId': 'local-b'},
                'albums': [],
              },
            ),
          ],
        ),
      ],
    );

    expect(find.text('Photos archive (1/2)'), findsOneWidget);
    expect(find.text('Photos archive (2/2)'), findsOneWidget);
    expect(find.text('local-a'), findsOneWidget);
    expect(find.text('local-b'), findsOneWidget);
    expect(find.text('Trip'), findsOneWidget);
    expect(find.text('true'), findsWidgets);
    expect(find.text('deleted'), findsOneWidget);
  });
}
