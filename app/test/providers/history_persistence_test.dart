import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:fensy/providers/history_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('WatchHistoryItem progress and remainingText work correctly', () {
    final item = WatchHistoryItem(
      id: 'test-1',
      title: 'Inception',
      streamUrl: 'http://example.com/1.mkv',
      positionMs: 600000, // 10 minutes
      durationMs: 3600000, // 60 minutes
      lastWatchedAt: DateTime.now(),
    );

    expect(item.progress, closeTo(1 / 6, 0.01));
    expect(item.remainingText, equals('50 min left'));
    expect(item.isCompleted, isFalse);
  });

  test('WatchHistoryNotifier saves and restores from SharedPreferences', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(watchHistoryProvider.notifier).updateProgress(
          id: 'test-dune',
          title: 'Dune: Part Two',
          streamUrl: 'http://example.com/dune.mkv',
          position: const Duration(minutes: 45),
          duration: const Duration(hours: 2, minutes: 46),
        );

    final history = container.read(watchHistoryProvider);
    expect(history.length, equals(1));
    expect(history.first.id, equals('test-dune'));
    expect(history.first.positionMs, equals(const Duration(minutes: 45).inMilliseconds));

    // Verify continueWatchingProvider includes it
    final continueWatching = container.read(continueWatchingProvider);
    expect(continueWatching.length, equals(1));
    expect(continueWatching.first.title, equals('Dune: Part Two'));

    // Create a new notifier and verify restoration from SharedPreferences
    final restoredNotifier = WatchHistoryNotifier();
    addTearDown(restoredNotifier.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(restoredNotifier.state.length, equals(1));
    expect(restoredNotifier.state.first.id, equals('test-dune'));
  });

  test('TV show episodes use compound keys and continueWatching filters properly', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(watchHistoryProvider.notifier);

    // Watch Episode 1 for 20m
    await notifier.updateProgress(
      id: 'show-1',
      mediaId: 'show-1',
      title: 'Breaking Bad',
      streamUrl: 'http://example.com/s1e1.mkv',
      position: const Duration(minutes: 20),
      duration: const Duration(minutes: 50),
      seasonNum: 1,
      episodeNum: 1,
      episodeTitle: 'Pilot',
    );

    // Watch Episode 2 for 25m
    await notifier.updateProgress(
      id: 'show-1',
      mediaId: 'show-1',
      title: 'Breaking Bad',
      streamUrl: 'http://example.com/s1e2.mkv',
      position: const Duration(minutes: 25),
      duration: const Duration(minutes: 50),
      seasonNum: 1,
      episodeNum: 2,
      episodeTitle: "Cat's in the Bag...",
    );

    final history = container.read(watchHistoryProvider);
    // Both episodes must exist in history without collision!
    expect(history.length, equals(2));
    expect(history.any((h) => h.id == 'show-1_s1e1'), isTrue);
    expect(history.any((h) => h.id == 'show-1_s1e2'), isTrue);

    // In Continue Watching, only the latest episode of Breaking Bad should appear
    final continueWatching = container.read(continueWatchingProvider);
    expect(continueWatching.length, equals(1));
    expect(continueWatching.first.id, equals('show-1_s1e2'));

    // Threshold test: item with < 15 seconds watched should NOT appear in Continue Watching
    await notifier.updateProgress(
      id: 'movie-brief',
      title: 'Brief Clicked Movie',
      streamUrl: 'http://example.com/brief.mkv',
      position: const Duration(seconds: 10), // only 10s
      duration: const Duration(minutes: 100),
    );
    expect(container.read(continueWatchingProvider).any((h) => h.id == 'movie-brief'), isFalse);

    // Completion test: item at >= 90% should be marked completed and excluded from Continue Watching
    await notifier.updateProgress(
      id: 'movie-done',
      title: 'Nearly Finished Movie',
      streamUrl: 'http://example.com/done.mkv',
      position: const Duration(minutes: 55), // 55m / 60m = 91.6%
      duration: const Duration(minutes: 60),
    );
    final historyAfterDone = container.read(watchHistoryProvider);
    final finishedItem = historyAfterDone.firstWhere((h) => h.id == 'movie-done');
    expect(finishedItem.isCompleted, isTrue);
    expect(container.read(continueWatchingProvider).any((h) => h.id == 'movie-done'), isFalse);

    // Cap test: Continue Watching must strictly cap at 5 items
    for (int i = 1; i <= 8; i++) {
      await notifier.updateProgress(
        id: 'movie-cap-$i',
        title: 'Movie Cap $i',
        streamUrl: 'http://example.com/cap$i.mkv',
        position: const Duration(minutes: 30),
        duration: const Duration(minutes: 100),
      );
    }
    final cappedContinue = container.read(continueWatchingProvider);
    expect(cappedContinue.length, equals(5));
  });

  test('Playing same media from downloads and home page deduplicates in continueWatching', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(watchHistoryProvider.notifier);

    // 1. Play from downloads page (stored with compound or task ID)
    await notifier.updateProgress(
      id: 'movie_123_498273948',
      mediaId: 'movie_123',
      title: 'Dune: Part Two',
      streamUrl: 'C:\\Users\\User\\Downloads\\dune.mkv',
      position: const Duration(minutes: 30),
      duration: const Duration(hours: 2, minutes: 40),
    );

    // 2. Play from home page (stored with canonical ID)
    await notifier.updateProgress(
      id: 'movie_123',
      mediaId: 'movie_123',
      title: 'Dune: Part Two',
      streamUrl: 'http://example.com/dune.mkv',
      position: const Duration(minutes: 45),
      duration: const Duration(hours: 2, minutes: 40),
    );

    // Expect exactly 1 history item and 1 continue watching item
    final history = container.read(watchHistoryProvider);
    expect(history.length, equals(1));
    expect(history.first.mediaId, equals('movie_123'));
    expect(history.first.positionMs, equals(const Duration(minutes: 45).inMilliseconds));

    final continueWatching = container.read(continueWatchingProvider);
    expect(continueWatching.length, equals(1));
    expect(continueWatching.first.mediaId, equals('movie_123'));
  });

  test('Remove from Continue Watching keeps watch history intact for ML feed', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(watchHistoryProvider.notifier);

    await notifier.updateProgress(
      id: 'dl-movie_1_887723',
      mediaId: 'dl-movie_1',
      title: 'Savage Family Diggers S1E1',
      streamUrl: '/downloads/dl-movie_1.mkv',
      position: const Duration(minutes: 10),
      duration: const Duration(minutes: 50),
      seasonNum: 1,
      episodeNum: 1,
    );

    // It shows up in Continue Watching...
    expect(container.read(continueWatchingProvider).any((h) => h.id == 'dl-movie_1_s1e1'), isTrue);
    // ...and in history.
    expect(container.read(watchHistoryProvider).length, equals(1));

    // User dismisses it from the Continue Watching rail.
    await notifier.removeFromContinueWatching('dl-movie_1_s1e1');

    // Gone from Continue Watching...
    expect(container.read(continueWatchingProvider).any((h) => h.id == 'dl-movie_1_s1e1'), isFalse);
    // ...but still present in history as the RecSys fallback signal.
    final history = container.read(watchHistoryProvider);
    expect(history.length, equals(1));
    expect(history.first.id, equals('dl-movie_1_s1e1'));
    expect(history.first.hiddenFromContinue, isTrue);
    expect(history.first.positionMs, equals(const Duration(minutes: 10).inMilliseconds));

    // Persistence: the hidden flag survives a save/load round-trip.
    final savedJson = (await SharedPreferences.getInstance()).getString('fensy_watch_history')!;
    final reloaded = (jsonDecode(savedJson) as List)
        .map((e) => WatchHistoryItem.fromJson(Map<String, dynamic>.from(e)))
        .toList();
    expect(reloaded.first.hiddenFromContinue, isTrue);

    // Resuming playback re-surfaces it in Continue Watching.
    await notifier.updateProgress(
      id: 'dl-movie_1_s1e1',
      mediaId: 'dl-movie_1',
      title: 'Savage Family Diggers S1E1',
      streamUrl: 'http://example.com/s1e1.mkv',
      position: const Duration(minutes: 12),
      duration: const Duration(minutes: 50),
      seasonNum: 1,
      episodeNum: 1,
    );
    expect(container.read(continueWatchingProvider).any((h) => h.id == 'dl-movie_1_s1e1'), isTrue);
  });

  test('Transient zero-position tick after resume does not destroy progress', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(watchHistoryProvider.notifier);

    await notifier.updateProgress(
      id: 'prog-movie',
      mediaId: 'prog-movie',
      title: 'Progress Movie',
      streamUrl: 'http://example.com/p.mkv',
      position: const Duration(minutes: 40),
      duration: const Duration(minutes: 100),
    );

    // mpv hiccup: position event at 0:00 lands right after a resume.
    await notifier.updateProgress(
      id: 'prog-movie',
      mediaId: 'prog-movie',
      title: 'Progress Movie',
      streamUrl: 'http://example.com/p.mkv',
      position: Duration.zero,
      duration: const Duration(minutes: 100),
    );

    final item = container.read(watchHistoryProvider).first;
    expect(item.positionMs, equals(const Duration(minutes: 40).inMilliseconds),
        reason: 'regressive zero tick must not erase 40 minutes of progress');
    expect(container.read(continueWatchingProvider).any((h) => h.id == 'prog-movie'), isTrue);
  });

  test('Explicit restart (Start Over) resets progress despite regression guard', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(watchHistoryProvider.notifier);

    await notifier.updateProgress(
      id: 'restart-movie',
      mediaId: 'restart-movie',
      title: 'Restart Movie',
      streamUrl: 'http://example.com/r.mkv',
      position: const Duration(minutes: 40),
      duration: const Duration(minutes: 100),
    );

    await notifier.updateProgress(
      id: 'restart-movie',
      mediaId: 'restart-movie',
      title: 'Restart Movie',
      streamUrl: 'http://example.com/r.mkv',
      position: Duration.zero,
      duration: const Duration(minutes: 100),
      allowProgressRegression: true,
    );

    expect(
      container.read(watchHistoryProvider).first.positionMs,
      equals(0),
      reason: 'user-intended Start Over must win over the regression guard',
    );
  });

  test('Multi-part movies with shared base titles stay separate entries', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(watchHistoryProvider.notifier);

    await notifier.updateProgress(
      id: 'saga',
      mediaId: 'saga',
      title: 'Infinity Saga - Part 1',
      streamUrl: 'http://example.com/p1.mkv',
      position: const Duration(minutes: 30),
      duration: const Duration(minutes: 100),
    );

    await notifier.updateProgress(
      id: 'saga2',
      mediaId: 'saga2',
      title: 'Infinity Saga - Part 2',
      streamUrl: 'http://example.com/p2.mkv',
      position: const Duration(minutes: 20),
      duration: const Duration(minutes: 110),
    );

    final history = container.read(watchHistoryProvider);
    expect(history.length, equals(2), reason: 'distinct mediaIds must not merge by title');
    expect(history.any((h) => h.id == 'saga'), isTrue);
    expect(history.any((h) => h.id == 'saga2'), isTrue);
  });

  test('Legacy row without mediaId still dedupes by base title', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(watchHistoryProvider.notifier);

    // Simulate a pre-mediaId row loaded from old storage.
    final legacy = WatchHistoryItem(
      id: 'old-id-1',
      mediaId: '',
      title: 'Old Movie - Extended',
      streamUrl: 'http://example.com/old.mkv',
      positionMs: const Duration(minutes: 15).inMilliseconds,
      durationMs: const Duration(minutes: 100).inMilliseconds,
      lastWatchedAt: DateTime.now(),
    );
    await notifier.restoreForTest([legacy]);

    await notifier.updateProgress(
      id: 'http://brand-new-id-77',
      mediaId: 'http://brand-new-id-77',
      title: 'Old Movie - Extended Cut',
      streamUrl: 'http://example.com/new.mkv',
      position: const Duration(minutes: 22),
      duration: const Duration(minutes: 100),
    );

    final history = container.read(watchHistoryProvider);
    expect(history.length, equals(1),
        reason: 'legacy rows (no mediaId) merge by title as before');
    expect(history.first.title, equals('Old Movie - Extended Cut'));
    expect(history.first.positionMs, equals(const Duration(minutes: 22).inMilliseconds));
  });

  test('WatchHistoryItem serializes/deserializes pluginId and handles legacy JSON without pluginId', () {
    final withPlugin = WatchHistoryItem(
      id: 'item-1',
      title: 'Scoped Movie',
      streamUrl: 'http://example.com/1.mkv',
      positionMs: 120000,
      durationMs: 3600000,
      lastWatchedAt: DateTime.utc(2026, 1, 1),
      pluginId: 'plugin.a',
    );

    final jsonWithPlugin = withPlugin.toJson();
    expect(jsonWithPlugin['pluginId'], equals('plugin.a'));
    final restoredWithPlugin = WatchHistoryItem.fromJson(jsonWithPlugin);
    expect(restoredWithPlugin.pluginId, equals('plugin.a'));

    final legacyItem = WatchHistoryItem(
      id: 'item-legacy',
      title: 'Legacy Movie',
      streamUrl: 'http://example.com/legacy.mkv',
      positionMs: 120000,
      durationMs: 3600000,
      lastWatchedAt: DateTime.utc(2026, 1, 1),
    );
    final legacyJson = legacyItem.toJson();
    expect(legacyJson.containsKey('pluginId'), isFalse);
    final restoredLegacy = WatchHistoryItem.fromJson(legacyJson);
    expect(restoredLegacy.pluginId, isNull);
  });

  test('updateProgress with same id ("42") but different pluginId ("plugin.a" vs "plugin.b") keeps both items separate', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(watchHistoryProvider.notifier);

    await notifier.updateProgress(
      id: '42',
      mediaId: '42',
      title: 'Movie 42 (Plugin A)',
      streamUrl: 'http://plugin-a.example.com/42.mkv',
      position: const Duration(minutes: 20),
      duration: const Duration(minutes: 100),
      pluginId: 'plugin.a',
    );

    await notifier.updateProgress(
      id: '42',
      mediaId: '42',
      title: 'Movie 42 (Plugin B)',
      streamUrl: 'http://plugin-b.example.com/42.mkv',
      position: const Duration(minutes: 35),
      duration: const Duration(minutes: 100),
      pluginId: 'plugin.b',
    );

    final history = container.read(watchHistoryProvider);
    expect(history.length, equals(2));
    expect(history.any((h) => h.id == '42' && h.pluginId == 'plugin.a'), isTrue);
    expect(history.any((h) => h.id == '42' && h.pluginId == 'plugin.b'), isTrue);
    expect(notifier.getItem('42', pluginId: 'plugin.a')?.title, equals('Movie 42 (Plugin A)'));
    expect(notifier.getItem('42', pluginId: 'plugin.b')?.title, equals('Movie 42 (Plugin B)'));
  });

  test('continueWatchingProvider filters by activeSourceProvider while keeping legacy and matching pluginId items', () async {
    final sourceA = YamlSourceEngine.fromYamlString('''
id: plugin.a
name: Plugin A
version: 1.0.0
base_url: http://plugin-a.example.com
''');

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(watchHistoryProvider.notifier);

    await notifier.updateProgress(
      id: 'legacy-1',
      mediaId: 'legacy-1',
      title: 'Legacy Movie',
      streamUrl: 'http://example.com/legacy.mkv',
      position: const Duration(minutes: 15),
      duration: const Duration(minutes: 90),
    );

    await notifier.updateProgress(
      id: '42',
      mediaId: '42',
      title: 'Shared Title',
      streamUrl: 'http://plugin-a.example.com/42.mkv',
      position: const Duration(minutes: 20),
      duration: const Duration(minutes: 100),
      pluginId: 'plugin.a',
    );

    await notifier.updateProgress(
      id: '42',
      mediaId: '42',
      title: 'Shared Title',
      streamUrl: 'http://plugin-b.example.com/42.mkv',
      position: const Duration(minutes: 35),
      duration: const Duration(minutes: 100),
      pluginId: 'plugin.b',
    );

    // When activeSourceProvider is null, both plugin items and legacy appear without clobbering each other
    final unfiltered = container.read(continueWatchingProvider);
    expect(unfiltered.length, equals(3));

    // When activeSourceProvider is set to plugin.a, plugin.b is filtered out while legacy and plugin.a remain
    container.read(activeSourceProvider.notifier).state = sourceA;
    final filtered = container.read(continueWatchingProvider);
    expect(filtered.length, equals(2));
    expect(filtered.any((h) => h.pluginId == 'plugin.a' && h.id == '42'), isTrue);
    expect(filtered.any((h) => h.pluginId == null && h.id == 'legacy-1'), isTrue);
    expect(filtered.any((h) => h.pluginId == 'plugin.b'), isFalse);
  });
}
