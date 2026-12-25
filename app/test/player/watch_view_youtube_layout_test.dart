import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/plugins/models/playable_source.dart';
import 'package:fensy/ui/measure.dart';
import 'package:fensy/ui/view_scope.dart';
import 'package:fensy/views/player/watch_view.dart';

void main() {
  const testSeriesItem = MediaItem(
    id: 'series-coke-studio',
    title: 'Bulbuli | Coke Studio Bangla | Season One',
    type: MediaType.series,
    year: '2024',
    quality: '1080p FHD',
    duration: '5:46',
    synopsis: 'A Bengali Ghazal written by Kazi Nazrul Islam, the National Poet of Bangladesh.',
  );

  Widget buildTestableWatchView(ProviderContainer container, Size size) {
    return UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        localizationsDelegates: const [
          AppLocalizations.delegate,
          AppUiLocalizations.delegate,
          DefaultMaterialLocalizations.delegate,
          DefaultWidgetsLocalizations.delegate,
        ],
        builder: (context, child) => ViewScope(
          size: size,
          isMobile: size.width < 900,
          child: MeasureScope(
            measure: Measure.of(context, 1.0),
            child: child!,
          ),
        ),
        home: const WatchView(item: testSeriesItem),
      ),
    );
  }

  testWidgets('WatchView renders YouTube desktop 2-column layout on wide screen',
      (WidgetTester tester) async {
    const desktopSize = Size(1280, 800);
    tester.view.physicalSize = desktopSize;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/bulbuli.mkv',
          title: 'Bulbuli | Coke Studio Bangla | Season One',
          mediaItem: testSeriesItem,
          autoPlay: false,
        );

    await tester.pumpWidget(buildTestableWatchView(container, desktopSize));
    await tester.pumpAndSettle();

    // Verify title is rendered
    expect(find.text('Bulbuli | Coke Studio Bangla | Season One'), findsWidgets);

    // Verify action pills exist (Like and Share removed)
    expect(find.text('Like'), findsNothing);
    expect(find.text('Share'), findsNothing);
    expect(find.text('Download'), findsOneWidget);
    expect(find.text('Audio'), findsOneWidget);
    expect(find.text('Subtitles'), findsOneWidget);

    // Verify Description Card with clean header and expandable text
    expect(find.text('BDIX Stream'), findsNothing);
    expect(find.text('More'), findsOneWidget);

    // Tap More to expand description
    await tester.tap(find.text('More'));
    await tester.pumpAndSettle();
    expect(find.text('Less'), findsOneWidget);

    // Tap Less to collapse
    await tester.tap(find.text('Less'));
    await tester.pumpAndSettle();
    expect(find.text('More'), findsOneWidget);

    // Verify action pills and Details card
    expect(find.text('Download'), findsOneWidget);
    expect(find.text('Details'), findsOneWidget);

    // Tap Subtitles pill opens subtitles modal bottom sheet
    await tester.tap(find.text('Subtitles'));
    await tester.pumpAndSettle();
    expect(find.text('Settings'), findsOneWidget);
    await tester.tapAt(const Offset(20, 20));
    await tester.pumpAndSettle();
  });

  testWidgets('WatchView renders YouTube mobile stacked layout on narrow screen',
      (WidgetTester tester) async {
    const mobileSize = Size(400, 850);
    tester.view.physicalSize = mobileSize;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/bulbuli.mkv',
          title: 'Bulbuli | Coke Studio Bangla | Season One',
          mediaItem: testSeriesItem,
          autoPlay: false,
        );

    await tester.pumpWidget(buildTestableWatchView(container, mobileSize));
    await tester.pumpAndSettle();

    // Verify title is rendered and FTP source row is removed
    expect(find.text('Bulbuli | Coke Studio Bangla | Season One'), findsWidgets);
    expect(find.text('BDIX Verified • High-Speed Stream'), findsNothing);

    // Verify mobile action pills scrollable row (Like and Share removed)
    expect(find.text('Like'), findsNothing);
    expect(find.text('Share'), findsNothing);
    expect(find.text('Download'), findsOneWidget);
  });

  testWidgets(
      'WatchView restores full series episode list when opened from mini player',
      (WidgetTester tester) async {
    const mobileSize = Size(400, 850);
    tester.view.physicalSize = mobileSize;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    final testPlayable = PlayableSource(
      title: 'Bulbuli | Coke Studio Bangla',
      isMovie: false,
      seasons: [
        PlayableSeason(
          seasonName: 'Season 1',
          episodes: [
            PlayableEpisode(
                title: 'Episode 1 - Intro', link: 'http://example.com/ep1.mkv'),
            PlayableEpisode(
                title: 'Episode 2 - Main Track',
                link: 'http://example.com/ep2.mkv'),
          ],
        ),
      ],
    );

    // Simulate media currently playing with playable cached (as left by mini player)
    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/ep1.mkv',
          title: 'Episode 1 - Intro',
          mediaItem: testSeriesItem,
          playable: testPlayable,
          autoPlay: false,
        );

    // Restore to WatchView
    await tester.pumpWidget(buildTestableWatchView(container, mobileSize));
    await tester.pumpAndSettle();

    // Verify full series episode list is rendered
    expect(find.text('Episodes'), findsOneWidget);
    expect(find.text('Episode 1 - Intro'), findsWidgets);
    expect(find.text('Episode 2 - Main Track'), findsOneWidget);
  });

  testWidgets(
      'WatchView renders desktop queue column and season chips',
      (WidgetTester tester) async {
    const desktopSize = Size(1280, 800);
    tester.view.physicalSize = desktopSize;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    final testPlayable = PlayableSource(
      title: 'Bulbuli | Coke Studio Bangla',
      isMovie: false,
      seasons: [
        PlayableSeason(
          seasonName: 'Season 1',
          episodes: [
            PlayableEpisode(
                title: 'Episode 1 - Intro', link: 'http://example.com/ep1.mkv'),
            PlayableEpisode(
                title: 'Episode 2 - Main Track',
                link: 'http://example.com/ep2.mkv'),
          ],
        ),
        PlayableSeason(
          seasonName: 'Season 2',
          episodes: [
            PlayableEpisode(
                title: 'Episode 1 - S2', link: 'http://example.com/s2ep1.mkv'),
          ],
        ),
      ],
    );

    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/ep1.mkv',
          title: 'Episode 1 - Intro',
          mediaItem: testSeriesItem,
          playable: testPlayable,
          autoPlay: false,
        );

    await tester.pumpWidget(buildTestableWatchView(container, desktopSize));
    await tester.pumpAndSettle();

    // Verify queue container and Season Filter Chips
    expect(find.text('Season 1'), findsWidgets);
    expect(find.text('Season 2'), findsOneWidget);
  });
}
