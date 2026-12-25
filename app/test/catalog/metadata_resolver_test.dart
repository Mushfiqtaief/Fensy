import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fensy/catalog/metadata_resolver.dart';
import 'package:fensy/plugins/models/media_item.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'fensy_imdb_meta_series:money heist:2017': 'tt6468322',
      'fensy_imdb_meta_series:la casa de papel:2017': 'tt6468322',
    });
  });

  group('MetadataResolver Tests', () {
    test('returns cached IMDb ID for alternate titles with zero network', () async {
      final resolver = MetadataResolver.instance;

      final id1 = await resolver.resolveImdbId(
        'Money Heist',
        type: MediaType.series,
        year: 2017,
      );
      final id2 = await resolver.resolveImdbId(
        'La Casa de Papel',
        type: MediaType.series,
        year: 2017,
      );

      expect(id1, 'tt6468322');
      expect(id2, 'tt6468322');
      expect(id1, equals(id2));
    });
  });
}
