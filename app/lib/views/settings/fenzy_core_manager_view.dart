import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:fensy/common/context.dart';
import 'package:fensy/core/mihomo_controller.dart';
import 'package:fensy/core/providers/mihomo_telemetry_providers.dart';
import 'package:fensy/core/sync/remote_config_sync_service.dart';
import 'package:fensy/ui/card.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/list.dart';
import 'package:fensy/ui/scaffold.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';

class FenzyCoreManagerView extends ConsumerStatefulWidget {
  const FenzyCoreManagerView({super.key});

  @override
  ConsumerState<FenzyCoreManagerView> createState() => _FenzyCoreManagerViewState();
}

class _FenzyCoreManagerViewState extends ConsumerState<FenzyCoreManagerView> {
  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final status = ref.watch(currentCoreStatusProvider);
    final remoteSync = ref.watch(remoteConfigSyncProvider);
    final mihomo = MihomoController.instance;

    final statusColor = switch (status) {
      MihomoStatus.running => Colors.green,
      MihomoStatus.starting => Colors.orange,
      MihomoStatus.error => colorScheme.error,
      MihomoStatus.stopped => colorScheme.onSurfaceVariant,
    };

    final statusLabel = switch (status) {
      MihomoStatus.running => 'Running',
      MihomoStatus.starting => 'Starting',
      MihomoStatus.error => 'Error',
      MihomoStatus.stopped => 'Stopped',
    };

    return CommonScaffold(
      title: 'Core',
      body: ListView(
        padding: EdgeInsets.only(
          top: context.contentTopPadding,
          bottom: 16 + context.bottomInset,
        ),
        children: [
          // Section 1: Status Card — the core is always-on and supervised by
          // the app; no manual stop/restart controls by design.
          Container(
            margin: const EdgeInsets.symmetric(horizontal: 16),
            padding: const EdgeInsets.all(20),
            decoration: ShapeDecoration(
              color: context.raisedSurfaceLevel.colorOf(colorScheme),
              shape: AppShape.xxl,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    CircleAvatar(
                      radius: 18,
                      backgroundColor: colorScheme.primary.withValues(alpha: 0.15),
                      child: GlyphIcon(
                        AppGlyphs.proxies,
                        color: colorScheme.primary,
                        size: 18,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        'Concord Core',
                        style: AppTextStyle.headline.of(context, emphasized: true),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      decoration: ShapeDecoration(
                        shape: AppShape.xs,
                        color: statusColor.withValues(alpha: 0.16),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: statusColor,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            statusLabel.toUpperCase(),
                            style: TextStyle(
                              color: statusColor,
                              fontWeight: FontWeight.bold,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (status == MihomoStatus.starting) ...[
                  const SizedBox(height: 14),
                  const LinearProgressIndicator(minHeight: 3),
                ],
                if (status == MihomoStatus.error && mihomo.lastError != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: ShapeDecoration(
                      shape: AppShape.xs,
                      color: colorScheme.errorContainer,
                    ),
                    child: Text(
                      mihomo.lastError!,
                      style: AppTextStyle.caption2.of(context).copyWith(
                            color: colorScheme.onErrorContainer,
                          ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 16),

          // Section 2: Security
          const InfoHeader(
            info: Info(
              label: 'Security',
              glyph: AppGlyphs.lock,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: generateGroup([
              const ListItem(
                title: Text('Loopback Proxy'),
                leading: GlyphIcon(AppGlyphs.lock),
                trailing: Text(
                  'Isolated',
                  style: TextStyle(fontFamily: 'JetBrainsMono', fontSize: 13),
                ),
              ),
              const ListItem(
                title: Text('External Access'),
                leading: GlyphIcon(AppGlyphs.proxies),
                trailing: Text(
                  'Blocked',
                  style: TextStyle(fontFamily: 'JetBrainsMono', fontSize: 13),
                ),
              ),
            ]),
          ),
          const SizedBox(height: 16),

          // Section 3: Configuration (read-only)
          const InfoHeader(
            info: Info(
              label: 'Configuration',
              glyph: AppGlyphs.sparkle,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: generateGroup([
              const ListItem(
                title: Text('Routing'),
                leading: GlyphIcon(AppGlyphs.sparkle),
                trailing: Text(
                  'Automatic',
                  style: TextStyle(fontFamily: 'JetBrainsMono', fontSize: 13),
                ),
              ),
              ListItem(
                title: const Text('Profile'),
                leading: const GlyphIcon(AppGlyphs.lock),
                trailing: Text(
                  remoteSync.mihomoVersion > 0
                      ? 'v${remoteSync.mihomoVersion}'
                      : 'Default',
                  style: const TextStyle(
                    fontFamily: 'JetBrainsMono',
                    fontSize: 13,
                  ),
                ),
              ),
            ]),
          ),
        ],
      ),
    );
  }
}
