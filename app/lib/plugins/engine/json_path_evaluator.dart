abstract final class JsonPathEvaluator {
  static final RegExp _bracketIndexRegex = RegExp(r'\[(\d+)\]');
  static final RegExp _wildcardIndexRegex = RegExp(r'\[\*\]');
  static final RegExp _templateRegex = RegExp(r'\{([^}]+)\}');
  static final Map<String, List<String>> _segmentCache = {};

  /// Extracts a value from a JSON structure using simple dot-notation path:
  /// Examples: `$` (root), `$.posts`, `$.pagination.pages`, `$.content`
  static dynamic extract(dynamic json, String path) {
    if (json == null) return null;
    final trimmed = path.trim();
    if (trimmed == '\$' || trimmed.isEmpty) {
      return json;
    }

    // Fast-path single-level property lookups on Map (covers ~90% of field mappings)
    if (json is Map) {
      if (trimmed.startsWith(r'$.') &&
          !trimmed.contains('[') &&
          trimmed.indexOf('.', 2) == -1) {
        return json[trimmed.substring(2)];
      }
      if (!trimmed.startsWith(r'$') &&
          !trimmed.contains('.') &&
          !trimmed.contains('[')) {
        return json[trimmed];
      }
    }

    final segments = _segmentCache.putIfAbsent(trimmed, () {
      var normalized = trimmed;
      if (normalized.startsWith(r'$.')) {
        normalized = normalized.substring(2);
      } else if (normalized.startsWith(r'$')) {
        normalized = normalized.substring(1);
      }

      // Normalize bracket indexing e.g. posts[0] -> posts.0 or $[0] -> 0
      normalized = normalized.replaceAllMapped(
        _bracketIndexRegex,
        (m) => '.${m.group(1)}',
      );
      // Normalize wildcard indexing e.g. items[*] -> items.* or $[*] -> *
      normalized = normalized.replaceAllMapped(
        _wildcardIndexRegex,
        (m) => '.*',
      );
      if (normalized.startsWith('.')) {
        normalized = normalized.substring(1);
      }
      return normalized.split('.');
    });

    dynamic current = json;

    if (segments.contains('*')) {
      return _walkWildcard(current, segments, 0);
    }

    for (final segment in segments) {
      if (current == null) return null;
      if (current is Map) {
        current = current[segment];
      } else if (current is List) {
        final index = int.tryParse(segment);
        if (index != null && index >= 0 && index < current.length) {
          current = current[index];
        } else {
          return null;
        }
      } else {
        return null;
      }
    }

    return current;
  }

  /// Walks [segments] from [index], expanding each `*` over lists/containers.
  /// Always returns a List; nested results are flattened, nulls are skipped.
  static List<dynamic> _walkWildcard(dynamic current, List<String> segments, int index) {
    for (var i = index; i < segments.length; i++) {
      final segment = segments[i];
      if (segment == '*') {
        if (current == null) return const [];
        if (current is! List) current = [current];
        final results = <dynamic>[];
        for (final element in current) {
          results.addAll(_walkWildcard(element, segments, i + 1));
        }
        return results;
      }
      if (current == null) return const [];
      if (current is Map) {
        current = current[segment];
      } else if (current is List) {
        final idx = int.tryParse(segment);
        if (idx == null || idx < 0 || idx >= current.length) return const [];
        current = current[idx];
      } else {
        return const [];
      }
      if (current == null) return const [];
    }
    if (current == null) return const [];
    return current is List ? List.of(current) : [current];
  }

  /// Evaluates template strings like `"{base_url}/uploads/{$.imageSm}"`.
  /// Replaces `{variable}` from [variables] map, and `{$.path}` by extracting from [json].
  static String evaluateTemplate(
    String template,
    dynamic json, {
    Map<String, String> variables = const {},
  }) {
    if (!template.contains('{')) return template;
    return template.replaceAllMapped(_templateRegex, (match) {
      final key = match.group(1)?.trim() ?? '';
      if (key.startsWith('\$')) {
        final extracted = extract(json, key);
        return extracted?.toString() ?? '';
      }
      if (variables.containsKey(key)) {
        return variables[key] ?? '';
      }
      return match.group(0)!;
    });
  }
}
