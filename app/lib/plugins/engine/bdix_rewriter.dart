abstract final class BdixRewriter {
  static final Map<String, String> _urlCache = {};
  static final Map<String, (String host, int? port)> _targetCache = {};

  static String rewriteUrl(String url, Map<String, String> rewriteMap) {
    if (url.trim().isEmpty || rewriteMap.isEmpty) {
      return url;
    }

    final cacheKey = '$url|${rewriteMap.hashCode}';
    final cached = _urlCache[cacheKey];
    if (cached != null) return cached;

    String result = url;

    try {
      final uri = Uri.parse(url);
      final host = uri.host;
      if (rewriteMap.containsKey(host)) {
        final target = rewriteMap[host]!.trim();
        final parsedTarget = _targetCache.putIfAbsent(target, () {
          final isRawIpv6 = target.contains(':') &&
              !target.contains('[') &&
              target.indexOf(':') != target.lastIndexOf(':');
          final targetNormalized = isRawIpv6 ? '[$target]' : target;
          final targetUri = Uri.parse('http://$targetNormalized');
          return (targetUri.host, targetUri.hasPort ? targetUri.port : null);
        });

        result = uri
            .replace(
              host: parsedTarget.$1,
              port: parsedTarget.$2 ?? (uri.hasPort ? uri.port : null),
            )
            .toString();
      }
    } catch (_) {}

    // Fallback: only replace host occurrences preceded by scheme:// to avoid corrupting paths/filenames
    if (result == url) {
      for (final entry in rewriteMap.entries) {
        final hostKey = entry.key;
        final target = entry.value.trim();
        if (result.contains('://$hostKey/')) {
          result = result.replaceAll('://$hostKey/', '://$target/');
          break;
        } else if (result.contains('://$hostKey:')) {
          // If target specifies port, replace host + old port cleanly
          final targetParts = target.split(':');
          final targetHost = targetParts[0];
          final targetPort = targetParts.length > 1 ? targetParts[1] : null;
          result = result.replaceFirstMapped(
            RegExp('://$hostKey:\\d+'),
            (m) => '://$targetHost${targetPort != null ? ":$targetPort" : ""}',
          );
          break;
        }
      }
    }

    if (_urlCache.length >= 256) {
      _urlCache.remove(_urlCache.keys.first);
    }
    _urlCache[cacheKey] = result;
    return result;
  }
}
