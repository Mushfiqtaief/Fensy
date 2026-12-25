import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/ui/measure.dart';
import 'package:fensy/views/downloads/downloads_state.dart';
import 'package:fensy/views/downloads/downloads_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('DownloadsView renders empty state when no tasks',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            AppUiLocalizations.delegate,
            DefaultMaterialLocalizations.delegate,
            DefaultWidgetsLocalizations.delegate,
          ],
          builder: (context, child) => MeasureScope(
            measure: Measure.of(context, 1.0),
            child: child!,
          ),
          home: const DownloadsView(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('No Downloads'), findsOneWidget);
  });

  testWidgets('DownloadsView renders task card when downloads exist',
      (WidgetTester tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    container.read(downloadsProvider.notifier).addTask(
          const DownloadTask(
            id: 'task-1',
            title: 'Inception (2010) 1080p',
            pluginName: 'CircleFTP',
            progress: 0.45,
            downloadedBytes: 450 * 1024 * 1024,
            totalBytes: 1000 * 1024 * 1024,
            speedBytesPerSec: 5 * 1024 * 1024,
          ),
        );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            AppUiLocalizations.delegate,
            DefaultMaterialLocalizations.delegate,
            DefaultWidgetsLocalizations.delegate,
          ],
          builder: (context, child) => MeasureScope(
            measure: Measure.of(context, 1.0),
            child: child!,
          ),
          home: const DownloadsView(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Inception (2010) 1080p'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    // Verify cancel download action is available on active download
    final cancelButton = find.byTooltip('Cancel download');
    expect(cancelButton, findsOneWidget);

    await tester.tap(cancelButton);
    await tester.pumpAndSettle();

    // Verify task is cancelled and removed
    expect(find.text('Inception (2010) 1080p'), findsNothing);
    expect(find.text('No Downloads'), findsOneWidget);
  });

  test('kDownloadThreads chunk boundaries cover exact byte span without gaps or overlaps', () {
    const totalBytes = 1502121711;
    final numThreads = DownloadsNotifier.kDownloadThreads;
    final chunkSize = (totalBytes / numThreads).ceil();
    int totalAllocated = 0;
    int previousEnd = -1;

    for (int i = 0; i < numThreads; i++) {
      final start = i * chunkSize;
      final end = (i == numThreads - 1) ? totalBytes - 1 : (i + 1) * chunkSize - 1;
      expect(start, equals(previousEnd + 1));
      final size = end - start + 1;
      totalAllocated += size;
      previousEnd = end;
    }

    expect(totalAllocated, equals(totalBytes));
    expect(previousEnd, equals(totalBytes - 1));
  });

  testWidgets('DownloadsView groups series episodes into a YouTube-style playlist and opens DownloadPlaylistView',
      (WidgetTester tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final notifier = container.read(downloadsProvider.notifier);
    // Standalone movie stays individual
    notifier.addTask(
      const DownloadTask(
        id: 'movie-1',
        mediaId: 'm-1',
        mediaTitle: 'Dune Part Two',
        mediaType: MediaType.movie,
        title: 'Dune Part Two (2024)',
        pluginName: 'Circle FTP',
        status: DownloadStatus.completed,
        progress: 1.0,
        totalBytes: 200 * 1024 * 1024,
        downloadedBytes: 200 * 1024 * 1024,
      ),
    );
    // Multi-episode series across Season 1 & Season 2 groups into a single playlist card
    notifier.addTask(
      const DownloadTask(
        id: 's-ep-2',
        mediaId: 'series-100',
        mediaTitle: 'Severance',
        mediaType: MediaType.series,
        seasonNum: 1,
        episodeNum: 2,
        episodeTitle: 'Half Loop',
        title: 'Severance - S1E2',
        pluginName: 'Circle FTP',
        status: DownloadStatus.downloading,
        progress: 0.5,
        totalBytes: 100 * 1024 * 1024,
        downloadedBytes: 50 * 1024 * 1024,
      ),
    );
    notifier.addTask(
      const DownloadTask(
        id: 's-ep-1',
        mediaId: 'series-100',
        mediaTitle: 'Severance',
        mediaType: MediaType.series,
        seasonNum: 1,
        episodeNum: 1,
        episodeTitle: 'Good News About Hell',
        title: 'Severance - S1E1',
        pluginName: 'Circle FTP',
        status: DownloadStatus.completed,
        progress: 1.0,
        totalBytes: 100 * 1024 * 1024,
        downloadedBytes: 100 * 1024 * 1024,
      ),
    );
    notifier.addTask(
      const DownloadTask(
        id: 's-ep-3',
        mediaId: 'series-100',
        mediaTitle: 'Severance',
        mediaType: MediaType.series,
        seasonNum: 2,
        episodeNum: 1,
        episodeTitle: 'Hello, Ms. Cobel',
        title: 'Severance - S2E1',
        pluginName: 'Circle FTP',
        status: DownloadStatus.paused,
        progress: 0.25,
        totalBytes: 100 * 1024 * 1024,
        downloadedBytes: 25 * 1024 * 1024,
      ),
    );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            AppUiLocalizations.delegate,
            DefaultMaterialLocalizations.delegate,
            DefaultWidgetsLocalizations.delegate,
          ],
          builder: (context, child) => MeasureScope(
            measure: Measure.of(context, 1.0),
            child: child!,
          ),
          home: const DownloadsView(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Standalone movie renders directly, while the 3 episodes collapse into 1 playlist card.
    expect(find.text('Dune Part Two (2024)'), findsOneWidget);
    expect(find.text('Severance'), findsOneWidget);
    expect(find.text('3 episodes'), findsOneWidget);
    expect(find.text('Good News About Hell'), findsNothing);

    // Tap the playlist card to open DownloadPlaylistView
    await tester.tap(find.text('Severance'));
    await tester.pumpAndSettle();

    expect(find.text('Play All'), findsOneWidget);
    expect(find.text('Pause All'), findsOneWidget);
    expect(find.text('All Seasons'), findsOneWidget);
    expect(find.text('Season 1'), findsOneWidget);
    expect(find.text('Season 2'), findsOneWidget);
    expect(find.text('Good News About Hell'), findsOneWidget);
    expect(find.text('Half Loop'), findsOneWidget);
    expect(find.text('Hello, Ms. Cobel'), findsOneWidget);

    // Filter by Season 2 -> only S2E1 remains visible
    await tester.tap(find.text('Season 2'));
    await tester.pumpAndSettle();
    expect(find.text('Hello, Ms. Cobel'), findsOneWidget);
    expect(find.text('Good News About Hell'), findsNothing);

    // Pause All updates active episode to paused
    await tester.tap(find.text('Pause All'));
    await tester.pumpAndSettle();
    expect(find.text('Resume All'), findsOneWidget);
  });
}
