import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:fensy/common/context.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/network/thumbnail_cache.dart';
import 'package:fensy/providers/history_providers.dart';
import 'package:fensy/ui/card.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/list.dart';
import 'package:fensy/ui/scaffold.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/typography.dart';
import 'package:fensy/views/settings/watch_history_view.dart';

class AppSettingsView extends ConsumerStatefulWidget {
  const AppSettingsView({super.key});

  @override
  ConsumerState<AppSettingsView> createState() => _AppSettingsViewState();
}

class _AppSettingsViewState extends ConsumerState<AppSettingsView> {
  int _cacheSizeBytes = 0;
  bool _calculatingCache = false;

  @override
  void initState() {
    super.initState();
    _calculateCacheSize();
  }

  Future<void> _calculateCacheSize() async {
    if (_calculatingCache) return;
    _calculatingCache = true;
    try {
      final cacheDir = await AppPaths.cacheDir;
      final dir = Directory(cacheDir);
      int total = 0;
      if (await dir.exists()) {
        await for (final e in dir.list(recursive: true, followLinks: false)) {
          if (e is File) {
            total += await e.length();
          }
        }
      }
      if (mounted) {
        setState(() {
          _cacheSizeBytes = total;
          _calculatingCache = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _calculatingCache = false);
    }
  }

  Future<void> _clearCache() async {
    try {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();

      await AppThumbnailCache.clearAll();

      final cacheDir = await AppPaths.cacheDir;
      final dir = Directory(cacheDir);
      if (await dir.exists()) {
        await dir.delete(recursive: true);
        await dir.create(recursive: true);
      }

      await _calculateCacheSize();

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Image and thumbnail cache cleared successfully.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      AppLogger.error('AppSettings', 'Failed to clear cache: $e', e);
    }
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  void _showImportWatchlistDialog(BuildContext context) {
    final controller = TextEditingController();
    showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: AppShape.all(AppCorner.alert),
        title: Text(
          'Import Favourites',
          style: AppTextStyle.headline.of(ctx, emphasized: true),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Paste JSON',
              style: AppTextStyle.caption1.of(ctx),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              maxLines: 8,
              style: const TextStyle(fontSize: 12, fontFamily: 'JetBrainsMono'),
              decoration: const InputDecoration(
                hintText: '[{"id": "...", "title": "..."}]',
                border: AppShape.input,
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(0),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () async {
              final count = await ref
                  .read(favoritesProvider.notifier)
                  .importFromJson(controller.text.trim());
              if (ctx.mounted) {
                Navigator.of(ctx).pop(count);
              }
            },
            child: const Text('Import'),
          ),
        ],
      ),
    ).then((importedCount) {
      controller.dispose();
      if (context.mounted && importedCount != null && importedCount > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Successfully imported $importedCount items to your Favourites!'),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final watchlistCount = ref.watch(favoritesProvider.select((l) => l.length));
    final historyCount =
        ref.watch(watchHistoryProvider.select((l) => l.length));

    return CommonScaffold(
      title: 'Preferences',
      body: ListView(
        padding: EdgeInsets.only(
          top: context.contentTopPadding,
          bottom: 16 + context.bottomInset,
        ),
        children: [
          // Section 1: Data
          const InfoHeader(
            info: Info(
              label: 'Data',
              glyph: AppGlyphs.cloudSync,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: generateGroup([
              ListItem.open(
                title: const Text('Watch History'),
                leading: const GlyphIcon(AppGlyphs.clock),
                trailing: Text(
                  '$historyCount',
                  style: AppTextStyle.caption1.of(context).copyWith(
                        color: colorScheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                ),
                widget: const WatchHistoryView(),
              ),
              ListItem(
                title: const Text('Export Favourites'),
                leading: const GlyphIcon(AppGlyphs.upload),
                trailing: Text(
                  '$watchlistCount',
                  style: AppTextStyle.caption1.of(context).copyWith(
                        color: colorScheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                ),
                onTap: () {
                  final json = ref.read(favoritesProvider.notifier).exportToJson();
                  Clipboard.setData(ClipboardData(text: json));
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text('Copied $watchlistCount favourites'),
                      duration: const Duration(seconds: 2),
                    ),
                  );
                },
              ),
              ListItem(
                title: const Text('Import Favourites'),
                leading: const GlyphIcon(AppGlyphs.cloudDownload),
                onTap: () => _showImportWatchlistDialog(context),
              ),
            ]),
          ),
          const SizedBox(height: 16),

          // Section 2: Storage
          const InfoHeader(
            info: Info(
              label: 'Storage',
              glyph: AppGlyphs.delete,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: generateGroup([
              ListItem(
                title: const Text('Clear Cache'),
                leading: const GlyphIcon(AppGlyphs.delete),
                trailing: Text(
                  _formatBytes(_cacheSizeBytes),
                  style: AppTextStyle.caption1.of(context).copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                ),
                onTap: _clearCache,
              ),
            ]),
          ),
        ],
      ),
    );
  }
}
