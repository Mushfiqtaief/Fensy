import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/player/player_factory.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/ui/liquid_glass.dart';
import 'package:fensy/ui/measure.dart';
import 'package:fensy/ui/view_scope.dart';
import 'package:fensy/views/player/watch_view.dart';

void main() {
  const testItem = MediaItem(
    id: 'test-dune',
    title: 'Dune: Part Two',
    type: MediaType.movie,
  );

  Widget buildTestableWatchView(ProviderContainer container) {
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
          size: const Size(1920, 1080),
          isMobile: false,
          child: MeasureScope(
            measure: Measure.of(context, 1.0),
            child: child!,
          ),
        ),
        home: const WatchView(item: testItem),
      ),
    );
  }

  testWidgets('WatchView renders video player controls and title',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/dune.mkv',
          title: 'Dune: Part Two',
          mediaItem: testItem,
          autoPlay: false,
        );

    await tester.pumpWidget(buildTestableWatchView(container));
    await tester.pumpAndSettle();

    expect(find.text('Dune: Part Two'), findsWidgets);
    expect(find.byIcon(Icons.replay_10), findsOneWidget);
    expect(find.byIcon(Icons.forward_10), findsOneWidget);
  });

  testWidgets('Vertical swipe on right half adjusts volume and shows volume HUD',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/dune.mkv',
          title: 'Dune: Part Two',
          mediaItem: testItem,
          autoPlay: false,
        );

    await tester.pumpWidget(buildTestableWatchView(container));
    await tester.pumpAndSettle();

    // Drag vertically on right half of player
    await tester.dragFrom(const Offset(1200, 200), const Offset(0, -50));
    await tester.pump();

    expect(find.byIcon(Icons.volume_up), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(LiquidGlassBox),
        matching: find.byIcon(Icons.volume_up),
      ),
      findsOneWidget,
    );

    // Let gesture recognizers and timers settle
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Vertical swipe on left half is disabled on desktop and does not show brightness HUD',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/dune.mkv',
          title: 'Dune: Part Two',
          mediaItem: testItem,
          autoPlay: false,
        );

    await tester.pumpWidget(buildTestableWatchView(container));
    await tester.pumpAndSettle();

    // Drag vertically down on left half of player (~700, 200)
    await tester.dragFrom(const Offset(700, 200), const Offset(0, 100));
    await tester.pump();

    // On desktop, brightness swipe is disabled so no brightness icon appears
    expect(find.byIcon(Icons.brightness_medium), findsNothing);
    expect(find.byIcon(Icons.brightness_low), findsNothing);
    expect(find.byIcon(Icons.brightness_high), findsNothing);

    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Double tap triggers seek ripple',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/dune.mkv',
          title: 'Dune: Part Two',
          mediaItem: testItem,
          autoPlay: false,
        );

    await tester.pumpWidget(buildTestableWatchView(container));
    await tester.pumpAndSettle();

    // Double tap right side of player (~1200, 200)
    await tester.tapAt(const Offset(1200, 200));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(const Offset(1200, 200));
    await tester.pump();

    expect(find.text('+10 s'), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets(
      'Horizontal drag triggers scrubbing HUD with target preview time',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/dune.mkv',
          title: 'Dune: Part Two',
          mediaItem: testItem,
          autoPlay: false,
        );
    final platform =
        container.read(playbackProvider.notifier).player.platform;
    if (platform is FakePlatformPlayer) {
      platform.emitDuration(const Duration(minutes: 90));
    }

    await tester.pumpWidget(buildTestableWatchView(container));
    await tester.pumpAndSettle();

    // Drag horizontally across player (x: 800 to 900)
    final gesture = await tester.startGesture(const Offset(800, 250));
    await gesture.moveBy(const Offset(100, 0));
    await tester.pump();

    // Fast forward icon appears in scrub HUD
    expect(find.byIcon(Icons.fast_forward), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(LiquidGlassBox),
        matching: find.byIcon(Icons.fast_forward),
      ),
      findsOneWidget,
    );

    await gesture.up();
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets(
      'Tapping minimize button triggers minimize to MiniPlayerDock',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/dune.mkv',
          title: 'Dune: Part Two',
          mediaItem: testItem,
          autoPlay: false,
        );

    await tester.pumpWidget(buildTestableWatchView(container));
    await tester.pumpAndSettle();

    // Tap minimize button
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pumpAndSettle();

    final state = container.read(playbackProvider);
    expect(state.isMinimized, isTrue);
  });

  testWidgets('WatchView renders prominent Back button in player and desktop layout',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/dune.mkv',
          title: 'Dune: Part Two',
          mediaItem: testItem,
          autoPlay: false,
        );

    await tester.pumpWidget(buildTestableWatchView(container));
    await tester.pumpAndSettle();

    // Both the desktop top navigation and the player controls overlay have an arrow_back button
    expect(find.byIcon(Icons.arrow_back), findsWidgets);
  });

  testWidgets('Offline downloaded video initializes with controls immediately without loading spinner',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    // Launch with local file path like Downloads page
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
          home: const WatchView(
            item: testItem,
            initialStreamUrl: 'C:\\Users\\User\\Downloads\\dune.mkv',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Controls must be visible immediately (e.g. forward/backward/play buttons)
    expect(find.byIcon(Icons.replay_10), findsOneWidget);
    expect(find.byIcon(Icons.forward_10), findsOneWidget);
    // CircularProgressIndicator must not block the controls
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('Lock and unlock controls',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/dune.mkv',
          title: 'Dune: Part Two',
          mediaItem: testItem,
          autoPlay: false,
        );

    await tester.pumpWidget(buildTestableWatchView(container));
    await tester.pumpAndSettle();

    // Tap lock button in top bar
    await tester.tap(find.byTooltip('Lock Screen'));
    await tester.pumpAndSettle();

    // Unlock controls button must appear
    final unlockButton = find.byIcon(Icons.lock);
    expect(unlockButton, findsOneWidget);
    expect(find.byTooltip('Unlock Controls'), findsOneWidget);

    // Tap unlock button to unlock
    await tester.tap(unlockButton);
    await tester.pumpAndSettle();

    expect(find.byTooltip('Unlock Controls'), findsNothing);
  });
}
