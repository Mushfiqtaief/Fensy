import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:fensy/common/common.dart';
import 'package:fensy/core/sync/remote_config_sync_service.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/models/plugin_sync_state.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:fensy/plugins/plugin_sync_service.dart';
import 'package:fensy/ui/context.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/models.dart';
import 'package:fensy/ui/motion.dart';
import 'package:fensy/ui/popup.dart';
import 'package:fensy/ui/scaffold.dart';
import 'package:fensy/ui/selection_mark.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';
import 'package:fensy/views/home/home_shell.dart';

class PluginManagerView extends ConsumerStatefulWidget {
  const PluginManagerView({super.key});

  @override
  ConsumerState<PluginManagerView> createState() => _PluginManagerViewState();
}

class _PluginManagerViewState extends ConsumerState<PluginManagerView> {
  Future<void> _syncFromServer() async {
    final manager = ref.read(pluginManagerProvider);
    final syncNotifier = ref.read(pluginSyncProvider.notifier);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Syncing plugins and databases from server...'),
        duration: Duration(seconds: 2),
      ),
    );
    await ref.read(remoteConfigSyncProvider.notifier).syncNow(force: true);
    await syncNotifier.syncAll(manager.enabledSources, force: true);
    if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final manager = ref.watch(pluginManagerProvider);
    ref.watch(categoryPrimaryIdsProvider);
    ref.watch(enabledPluginIdsProvider);
    final syncStates = ref.watch(pluginSyncProvider);
    final syncNotifier = ref.read(pluginSyncProvider.notifier);
    final remoteSync = ref.watch(remoteConfigSyncProvider);
    final colorScheme = Theme.of(context).colorScheme;

    return CommonScaffold(
      title: 'Plugins',
      iconActions: [
        IconButtonData(
          glyph: AppGlyphs.refresh,
          tooltip: 'Sync from Server',
          onPressed: remoteSync.isSyncing ? null : _syncFromServer,
        ),
      ],
      body: manager.sources.isEmpty
          ? Padding(
              padding: EdgeInsets.only(top: context.contentTopPadding),
              child: const FensyEmptyStatus(
                glyph: AppGlyphs.puzzle,
                title: 'No Plugins',
              ),
            )
          : ListView(
              padding: EdgeInsets.only(
                left: 16,
                right: 16,
                top: context.contentTopPadding + 8,
                bottom: 16 + context.bottomInset,
              ),
              children: [
                // Auto-Sync Database Schedule Card
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  decoration: ShapeDecoration(
                    shape: AppShape.md,
                    color: SurfaceLevel.card.colorOf(colorScheme),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const GlyphIcon(AppGlyphs.cloudSync, size: 20),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Auto-Sync',
                              style: AppTextStyle.body.of(context, emphasized: true),
                            ),
                          ),
                          Switch(
                            value: syncNotifier.autoSyncEnabled,
                            onChanged: (val) async {
                              await syncNotifier.setAutoSyncEnabled(val);
                              setState(() {});
                            },
                          ),
                        ],
                      ),
                      AnimatedSize(
                        duration: context.motionDuration(kMotionFast),
                        curve: kEaseOutStrong,
                        alignment: Alignment.topCenter,
                        child: syncNotifier.autoSyncEnabled
                            ? Padding(
                                padding: const EdgeInsets.only(top: 8, bottom: 2),
                                child: Wrap(
                                  spacing: 8,
                                  runSpacing: 6,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    Text(
                                      'Interval:',
                                      style: AppTextStyle.caption1.of(context).copyWith(
                                            color: colorScheme.onSurfaceVariant,
                                          ),
                                    ),
                                    for (final hours in [6, 12, 24])
                                      InkWell(
                                        onTap: () async {
                                          await syncNotifier
                                              .setAutoSyncIntervalHours(hours);
                                          setState(() {});
                                        },
                                        customBorder: AppShape.full,
                                        child: AnimatedContainer(
                                          duration:
                                              context.motionDuration(kMotionFast),
                                          curve: kEaseOutStrong,
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 12, vertical: 5),
                                          decoration: ShapeDecoration(
                                            shape: AppShape.full,
                                            color:
                                                syncNotifier.autoSyncIntervalHours ==
                                                        hours
                                                    ? colorScheme.primary
                                                    : SurfaceLevel.block
                                                        .colorOf(colorScheme),
                                          ),
                                          child: Text(
                                            '${hours}h',
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.bold,
                                              color:
                                                  syncNotifier.autoSyncIntervalHours ==
                                                          hours
                                                      ? colorScheme.onPrimary
                                                      : colorScheme
                                                          .onSurfaceVariant,
                                              fontFamily: 'JetBrainsMono',
                                            ),
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              )
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),

                // Installed Plugins List
                for (final source in manager.sources) ...[
                  _buildPluginCard(
                    context: context,
                    source: source,
                    isSelected: manager.isPrimaryInCategory(source.manifest.id),
                    canSetPrimary: !manager.isPrimaryInCategory(source.manifest.id) &&
                        manager.sourcesForCategory(isLiveTv: source.manifest.isLiveTv).length > 1,
                    syncState: syncStates[source.manifest.id] ?? syncNotifier.getState(source.manifest.id),
                    syncNotifier: syncNotifier,
                    manager: manager,
                    colorScheme: colorScheme,
                  ),
                  const SizedBox(height: 12),
                ],
              ],
            ),
    );
  }

  /// Small status icon shown before the plugin name reflecting the offline
  /// database lifecycle: available (idle), synced, downloading, failed, etc.
  Widget _buildDbStateIcon({
    required PluginSyncState syncState,
    required bool hasDbConfig,
    required ColorScheme colorScheme,
  }) {
    if (!hasDbConfig) {
      return Tooltip(
        message: 'Direct API mode (no offline database)',
        child: Icon(Icons.wifi, size: 16, color: colorScheme.onSurfaceVariant),
      );
    }
    return switch (syncState.status) {
      PluginSyncStatus.synced => Tooltip(
          message: 'Database synced (${syncState.formattedSize})',
          child: Icon(Icons.check_circle, size: 16, color: colorScheme.primary),
        ),
      PluginSyncStatus.syncing => Tooltip(
          message:
              'Downloading database ${(syncState.progress * 100).toInt()}%',
          child: SizedBox.square(
            dimension: 14,
            child: CircularProgressIndicator(
              value: syncState.progress > 0 ? syncState.progress : null,
              strokeWidth: 2.2,
            ),
          ),
        ),
      PluginSyncStatus.checking => Tooltip(
          message: 'Checking for database updates…',
          child: SizedBox.square(
            dimension: 14,
            child: CircularProgressIndicator(strokeWidth: 2.2),
          ),
        ),
      PluginSyncStatus.updateAvailable => Tooltip(
          message: 'Database update available — Sync from the menu',
          child: Icon(Icons.system_update_alt,
              size: 16, color: colorScheme.tertiary),
        ),
      PluginSyncStatus.failed => Tooltip(
          message: 'Sync failed: ${syncState.error ?? 'unknown error'}',
          child: Icon(Icons.error_outline, size: 16, color: colorScheme.error),
        ),
      PluginSyncStatus.idle => Tooltip(
          message: 'Offline database available — Sync from the menu',
          child: Icon(Icons.cloud_download_outlined,
              size: 16, color: colorScheme.onSurfaceVariant),
        ),
    };
  }

  Widget _buildPluginCard({
    required BuildContext context,
    required ContentSource source,
    required bool isSelected,
    required bool canSetPrimary,
    required PluginSyncState syncState,
    required PluginSyncService syncNotifier,
    required PluginManager manager,
    required ColorScheme colorScheme,
  }) {
    final manifest = source.manifest;
    final hasDbConfig = manifest.database?.enabled == true;
    final isSyncing = syncState.isSyncing;
    final menuItems = <CommonPopupMenuItem>[
      if (hasDbConfig)
        CommonPopupMenuItem(
          glyph: isSyncing ? AppGlyphs.close : AppGlyphs.cloudSync,
          label: isSyncing ? 'Cancel Sync' : 'Sync Database',
          onPressed: () {
            if (isSyncing) {
              syncNotifier.cancelSync(manifest.id);
            } else {
              unawaited(syncNotifier.enqueueSync(manifest, force: true));
            }
          },
        ),
      if (canSetPrimary)
        CommonPopupMenuItem(
          glyph: AppGlyphs.check,
          label: 'Set as Primary',
          onPressed: () {
            ref.read(primarySourceProvider.notifier).setPrimary(manifest.id);
            ref.read(activeSourceProvider.notifier).state =
                ref.read(modePrimarySourceProvider);
            unawaited(syncNotifier.handleActivePluginSwitched(manifest.id));
            setState(() {});
          },
        ),
    ];

    return Container(
      decoration: ShapeDecoration(
        shape: AppShape.md,
        color: SurfaceLevel.card.colorOf(colorScheme),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          _buildDbStateIcon(
            syncState: syncState,
            hasDbConfig: hasDbConfig,
            colorScheme: colorScheme,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    manifest.name,
                    style: AppTextStyle.headline.of(context, emphasized: true),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: ShapeDecoration(
                    shape: AppShape.xs,
                    color: SurfaceLevel.block.colorOf(colorScheme),
                  ),
                  child: Text(
                    manifest.isLiveTv ? 'LIVETV' : 'MOVIE',
                    style: AppTextStyle.caption2
                        .of(context, emphasized: true)
                        .copyWith(
                          color: manifest.isLiveTv
                              ? colorScheme.tertiary
                              : colorScheme.primary,
                          fontFamily: 'JetBrainsMono',
                          fontSize: 10,
                        ),
                  ),
                ),
                if (isSelected) ...[
                  const SizedBox(width: 8),
                  const SelectionBadge(size: 20),
                ],
              ],
            ),
          ),
          Switch(
            value: manager.isPluginEnabled(manifest.id),
            onChanged: (val) {
              ref.read(enabledPluginIdsProvider.notifier).setEnabled(manifest.id, val);
              ref.read(primarySourceProvider.notifier).refresh();
              ref.read(activeSourceProvider.notifier).state =
                  ref.read(modePrimarySourceProvider);
              unawaited(syncNotifier.handlePluginEnabledChanged(manifest.id, enabled: val));
              setState(() {});
            },
          ),
          if (menuItems.isNotEmpty) ...[
            const SizedBox(width: 4),
            CommonPopupBox(
              targetBuilder: (open) => IconButton(
                icon: const Icon(Icons.more_vert, size: 20),
                tooltip: 'Plugin Options',
                onPressed: open,
              ),
              popupBuilder: (_) => CommonPopupMenu(items: menuItems),
            ),
          ],
        ],
      ),
     );
   }
}

