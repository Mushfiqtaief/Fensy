import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('openMedia initializes position with startPosition', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    const testItem = MediaItem(
      id: 'test-resume',
      title: 'Interstellar',
      type: MediaType.movie,
    );

    await container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/stream.mkv',
          title: 'Interstellar',
          mediaItem: testItem,
          startPosition: const Duration(minutes: 32, seconds: 15),
          autoPlay: false,
        );

    final state = container.read(playbackProvider);
    expect(state.position, equals(const Duration(minutes: 32, seconds: 15)));
    expect(state.title, equals('Interstellar'));
    expect(state.isCompleted, isFalse);
    expect(state.duration, equals(Duration.zero));
  });

  test('openMedia resets isCompleted and duration from previous episode', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final notifier = container.read(playbackProvider.notifier);
    notifier.state = notifier.state.copyWith(
      isCompleted: true,
      duration: const Duration(minutes: 45),
    );
    expect(container.read(playbackProvider).isCompleted, isTrue);

    await notifier.openMedia(
      url: 'http://example.com/ep2.mkv',
      title: 'Episode 2',
      autoPlay: false,
    );

    final state = container.read(playbackProvider);
    expect(state.isCompleted, isFalse);
    expect(state.duration, equals(Duration.zero));
  });
}
