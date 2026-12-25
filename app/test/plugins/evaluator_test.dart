import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/plugins/engine/json_path_evaluator.dart';
import 'package:fensy/plugins/engine/bdix_rewriter.dart';

void main() {
  group('JsonPathEvaluator & BdixRewriter', () {
    final mockJson = {
      'pagination': {'active': 1, 'pages': 100, 'total': 2000},
      'posts': [
        {
          'id': 101,
          'title': 'Test Movie',
          'type': 'singleVideo',
          'imageSm': 'poster1.jpg',
        },
        {
          'id': 102,
          'title': 'Test Series',
          'type': 'series',
          'imageSm': 'poster2.jpg',
        }
      ],
      'content': 'http://index2.circleftp.net/FILE/Movie.mkv',
    };

    test('extracts root and nested properties correctly', () {
      expect(JsonPathEvaluator.extract(mockJson, '\$'), mockJson);
      expect(JsonPathEvaluator.extract(mockJson, '\$.pagination.pages'), 100);
      expect(JsonPathEvaluator.extract(mockJson, '\$.posts.0.title'), 'Test Movie');
      expect(JsonPathEvaluator.extract(mockJson, '\$.content'),
          'http://index2.circleftp.net/FILE/Movie.mkv');
    });

    test('evaluateTemplate substitutes variables and JSON properties', () {
      final template = '{base_url}/uploads/{\$.imageSm}';
      final item = (mockJson['posts'] as List)[0];

      final evaluated = JsonPathEvaluator.evaluateTemplate(
        template,
        item,
        variables: {'base_url': 'http://new.circleftp.net:5000'},
      );

      expect(evaluated, 'http://new.circleftp.net:5000/uploads/poster1.jpg');
    });

    test('BdixRewriter rewrites domain to BDIX direct IP', () {
      final original =
          'http://index2.circleftp.net/FILE/English%20Movies/test.mkv';
      final rewriteMap = {
        'index2.circleftp.net': '15.1.4.5',
        'ftp7.circleftp.net': '15.1.4.8',
      };

      final rewritten = BdixRewriter.rewriteUrl(original, rewriteMap);
      expect(rewritten, 'http://15.1.4.5/FILE/English%20Movies/test.mkv');
    });

    test('BdixRewriter preserves path and filename when domain appears in path', () {
      final original =
          'http://index2.circleftp.net:8080/media/index2.circleftp.net_sample.mp4?source=index2.circleftp.net';
      final rewriteMap = {
        'index2.circleftp.net': '15.1.4.5:9000',
      };

      final rewritten = BdixRewriter.rewriteUrl(original, rewriteMap);
      expect(rewritten, 'http://15.1.4.5:9000/media/index2.circleftp.net_sample.mp4?source=index2.circleftp.net');
    });

    test('BdixRewriter handles IPv6 address targets without port corruption', () {
      final original = 'http://source.media.local/stream.m3u8';
      final rewriteMap = {
        'source.media.local': '2001:db8::1',
      };

      final rewritten = BdixRewriter.rewriteUrl(original, rewriteMap);
      expect(rewritten, 'http://[2001:db8::1]/stream.m3u8');
    });

    test('BdixRewriter caches repeated rewrites and cleans duplicate colons in fallback', () {
      const original = 'http://bad-uri-schema:8080/file.mp4';
      final rewriteMap = {
        'bad-uri-schema': '10.0.0.1:9090',
      };

      final rewritten1 = BdixRewriter.rewriteUrl(original, rewriteMap);
      expect(rewritten1, 'http://10.0.0.1:9090/file.mp4');
      // Second call hits in-memory LRU cache
      final rewritten2 = BdixRewriter.rewriteUrl(original, rewriteMap);
      expect(rewritten2, equals(rewritten1));
    });
  });

  group('JsonPathEvaluator wildcard [*]', () {
    test('flattens nested wildcards and extracts leaf values', () {
      final json = {
        'data': {
          'results': [
            {'subjects': [ {'title': 'A'}, {'title': 'B'} ]},
            {'subjects': [ {'title': 'C'} ]},
          ],
        },
      };

      expect(JsonPathEvaluator.extract(json, '\$.data.results[*].subjects[*].title'),
          ['A', 'B', 'C'], reason: 'nested wildcards should flatten to a flat leaf list');
    });

    test('concatenates sibling arrays under a wildcard', () {
      final json = {
        'items': [
          {'tags': ['x']},
          {'tags': ['y', 'z']},
        ],
      };

      expect(JsonPathEvaluator.extract(json, '\$.items[*].tags'), ['x', 'y', 'z'],
          reason: 'arrays matched per element should be concatenated');
    });

    test('supports wildcard at root', () {
      expect(JsonPathEvaluator.extract([1, 2, 3], '\$[*]'), [1, 2, 3],
          reason: 'root wildcard should return all elements');
    });

    test('returns empty list when wildcard matches nothing', () {
      expect(JsonPathEvaluator.extract({'a': 1}, '\$.missing[*]'), [],
          reason: 'missing key under wildcard should yield empty list');
      expect(JsonPathEvaluator.extract({'a': []}, '\$.a[*].b'), [],
          reason: 'empty array under wildcard should yield empty list');
      expect(JsonPathEvaluator.extract({'a': [null]}, '\$.a[*].b'), [],
          reason: 'null elements under wildcard should be skipped');
    });

    test('wraps scalar under wildcard as one-element list', () {
      final json = {
        'a': {'b': 42},
      };

      expect(JsonPathEvaluator.extract(json, '\$.a[*].b'), [42],
          reason: 'non-list value under wildcard should wrap as one-element list');
    });

    test('mixes wildcard with index segments', () {
      final json = {
        'items': [
          {'covers': [ {'url': 'u1'} ]},
          {'covers': [ {'url': 'u2'} ]},
        ],
      };

      expect(JsonPathEvaluator.extract(json, '\$.items[*].covers[0].url'), ['u1', 'u2'],
          reason: 'wildcard mixed with numeric index should work');
    });
  });
}
