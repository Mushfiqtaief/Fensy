import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/player/ui/subtitle_settings_sheet.dart';
import 'package:fensy/ui/liquid_glass.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/text_style.dart';
import 'package:fensy/ui/typography.dart';

/// Dark glass tint over video so white HUD glyphs stay legible.
Color _hudTintOf(BuildContext context) =>
    LiquidGlassScope.of(context) ? const Color(0x52000000) : const Color(0xE614161C);

class PlayerControlsOverlay extends ConsumerStatefulWidget {
  const PlayerControlsOverlay({
    super.key,
    required this.onBack,
  });

  final VoidCallback onBack;

  @override
  ConsumerState<PlayerControlsOverlay> createState() =>
      _PlayerControlsOverlayState();
}

class _PlayerControlsOverlayState extends ConsumerState<PlayerControlsOverlay> {
  bool _visible = true;
  Timer? _hideTimer;
  Timer? _seekBadgeTimer;
  Offset? _doubleTapPosition;
  int _seekDeltaSeconds = 0;

  @override
  void initState() {
    super.initState();
    _startHideTimer();
  }

  void _startHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) {
        setState(() => _visible = false);
      }
    });
  }

  void _toggleVisibility() {
    setState(() => _visible = !_visible);
    if (_visible) {
      _startHideTimer();
    } else {
      _hideTimer?.cancel();
    }
  }

  void _handleDoubleTapSeek(double maxWidth, PlaybackNotifier notifier) {
    final pos = _doubleTapPosition;
    if (pos == null || maxWidth <= 0) return;
    final forward = pos.dx >= maxWidth / 2;
    final delta = forward ? 10 : -10;
    notifier.seekBy(Duration(seconds: delta));
    setState(() {
      _seekDeltaSeconds =
          (_seekDeltaSeconds == 0 || (_seekDeltaSeconds > 0) == forward)
              ? _seekDeltaSeconds + delta
              : delta;
    });
    _seekBadgeTimer?.cancel();
    _seekBadgeTimer = Timer(const Duration(milliseconds: 650), () {
      if (mounted) setState(() => _seekDeltaSeconds = 0);
    });
  }

  String _formatDuration(Duration d) {
    final hours = d.inHours;
    final minutes = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (hours > 0) {
      return '$hours:$minutes:$seconds';
    }
    return '$minutes:$seconds';
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _seekBadgeTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final title = ref.watch(playbackProvider.select((s) => s.title));
    final isPlaying = ref.watch(playbackProvider.select((s) => s.isPlaying));
    final isBuffering = ref.watch(playbackProvider.select((s) => s.isBuffering));
    final error = ref.watch(playbackProvider.select((s) => s.error));
    final notifier = ref.read(playbackProvider.notifier);
    final colorScheme = Theme.of(context).colorScheme;
    final hudTint = _hudTintOf(context);

    return LayoutBuilder(
      builder: (context, constraints) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _toggleVisibility,
        onDoubleTapDown: (details) =>
            _doubleTapPosition = details.localPosition,
        onDoubleTap: () =>
            _handleDoubleTapSeek(constraints.maxWidth, notifier),
        child: Stack(
          fit: StackFit.expand,
          children: [
            AnimatedOpacity(
              opacity: _visible ? 1.0 : 0.0,
              duration: const Duration(milliseconds: 250),
              curve: Curves.easeOutCubic,
              child: Visibility(
                visible: _visible,
                maintainState: true,
                child: IgnorePointer(
                  ignoring: !_visible,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        // Top Header HUD (single glass container; no nested backdrop blurs)
                        LiquidGlassBox(
                          tint: hudTint,
                          padding: const EdgeInsets.all(6),
                          child: Row(
                            children: [
                              IconButton(
                                icon: const Icon(Icons.arrow_back, color: Colors.white),
                                onPressed: widget.onBack,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  title ?? 'Streaming',
                                  style: AppTextStyle.headline
                                      .of(context, emphasized: true)
                                      .copyWith(color: Colors.white),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              const SizedBox(width: 4),
                              IconButton(
                                icon: const Icon(Icons.subtitles_outlined, color: Colors.white),
                                tooltip: 'Subtitles',
                                onPressed: () => _showSubtitleSelector(
                                  context,
                                  ref.read(playbackProvider),
                                  notifier,
                                  colorScheme,
                                ),
                              ),
                              IconButton(
                                icon: const Icon(Icons.audiotrack_outlined, color: Colors.white),
                                tooltip: 'Audio Track',
                                onPressed: () => _showAudioSelector(
                                  context,
                                  ref.read(playbackProvider),
                                  notifier,
                                  colorScheme,
                                ),
                              ),
                            ],
                          ),
                        ),

                      // Center Action Controls
                      if (error != null)
                        Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 24),
                              child: Text(
                                error,
                                style: const TextStyle(color: Colors.redAccent),
                                textAlign: TextAlign.center,
                              ),
                            ),
                            const SizedBox(height: 12),
                            FilledButton.icon(
                              onPressed: notifier.retry,
                              icon: const Icon(Icons.refresh),
                              label: const Text('Retry'),
                              style: FilledButton.styleFrom(shape: AppShape.full),
                            ),
                          ],
                        )
                      else
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            LiquidGlassIconButton(
                              size: 56,
                              iconSize: 36,
                              tint: hudTint,
                              icon: const Icon(Icons.replay_10),
                              onPressed: () {
                                _startHideTimer();
                                notifier.seekBy(const Duration(seconds: -10));
                              },
                            ),
                            const SizedBox(width: 32),
                            if (isBuffering)
                              const SizedBox(
                                width: 56,
                                height: 56,
                                child: CircularProgressIndicator(
                                  color: Colors.white,
                                  strokeWidth: 3.5,
                                ),
                              )
                            else
                              LiquidGlassIconButton(
                                size: 64,
                                iconSize: 44,
                                tint: colorScheme.primary.withValues(alpha: 0.55),
                                icon: Icon(
                                  isPlaying ? Icons.pause : Icons.play_arrow,
                                ),
                                onPressed: () {
                                  _startHideTimer();
                                  notifier.playOrPause();
                                },
                              ),
                            const SizedBox(width: 32),
                            LiquidGlassIconButton(
                              size: 56,
                              iconSize: 36,
                              tint: hudTint,
                              icon: const Icon(Icons.forward_10),
                              onPressed: () {
                                _startHideTimer();
                                notifier.seekBy(const Duration(seconds: 10));
                              },
                            ),
                          ],
                        ),

                      // Bottom Timeline HUD
                      _PlayerControlsTimelineBar(
                        tint: hudTint,
                        onScrubStart: () => _hideTimer?.cancel(),
                        onScrubEnd: _startHideTimer,
                        formatDuration: _formatDuration,
                      ),
                    ],
                  ),
                ),
              ),
              ),
            ),
            if (_seekDeltaSeconds != 0)
              Align(
                alignment: _seekDeltaSeconds < 0
                    ? const Alignment(-0.55, 0)
                    : const Alignment(0.55, 0),
                child: IgnorePointer(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 10,
                    ),
                    decoration: ShapeDecoration(
                      shape: AppShape.full,
                      color: hudTint,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _seekDeltaSeconds < 0
                              ? Icons.fast_rewind_rounded
                              : Icons.fast_forward_rounded,
                          color: Colors.white,
                          size: 20,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '${_seekDeltaSeconds > 0 ? '+' : ''}${_seekDeltaSeconds}s',
                          style: AppTextStyle.subheadline
                              .of(context, emphasized: true)
                              .copyWith(color: Colors.white),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  void _showSubtitleSelector(
    BuildContext context,
    PlaybackState playback,
    PlaybackNotifier notifier,
    ColorScheme colorScheme,
  ) {
    _hideTimer?.cancel();
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) {
        final currentSub = playback.track.subtitle;
        final tracks = playback.tracks.subtitle;
        final maxHeight = MediaQuery.sizeOf(ctx).height * 0.75;

        return LiquidGlassSheetContainer(
          constraints: BoxConstraints(maxHeight: maxHeight),
          showDragHandle: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.subtitles_outlined, size: 20),
                        const SizedBox(width: 10),
                        Text(
                          'Subtitles',
                          style: AppTextStyle.headline
                              .of(context, emphasized: true),
                        ),
                      ],
                    ),
                    TextButton.icon(
                      onPressed: () {
                        Navigator.pop(ctx);
                        SubtitleSettingsSheet.show(context);
                      },
                      icon: const Icon(Icons.tune, size: 16),
                      label: const Text('Settings'),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
              ListTile(
                leading: const Icon(Icons.subtitles_off_outlined),
                title: const Text('Off'),
                trailing: currentSub.id == 'no'
                    ? Icon(Icons.check, color: colorScheme.primary)
                    : null,
                onTap: () {
                  notifier.setSubtitleTrack(SubtitleTrack.no());
                  Navigator.pop(ctx);
                },
              ),
              ListTile(
                leading: const Icon(Icons.auto_awesome),
                title: const Text('Auto'),
                trailing: currentSub.id == 'auto'
                    ? Icon(Icons.check, color: colorScheme.primary)
                    : null,
                onTap: () {
                  notifier.setSubtitleTrack(SubtitleTrack.auto());
                  Navigator.pop(ctx);
                },
              ),
              ...tracks.map((track) {
                final isSelected = currentSub.id == track.id;
                final label =
                    track.title ?? track.language ?? 'Track ${track.id}';
                return ListTile(
                  leading: const Icon(Icons.closed_caption_outlined),
                  title: Text(label),
                  subtitle: track.language != null && track.title != null
                      ? Text(track.language!)
                      : null,
                  trailing: isSelected
                      ? Icon(Icons.check, color: colorScheme.primary)
                      : null,
                  onTap: () {
                    notifier.setSubtitleTrack(track);
                    Navigator.pop(ctx);
                  },
                );
              }),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    ).whenComplete(() {
      if (mounted) _startHideTimer();
    });
  }

  void _showAudioSelector(
    BuildContext context,
    PlaybackState playback,
    PlaybackNotifier notifier,
    ColorScheme colorScheme,
  ) {
    _hideTimer?.cancel();
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) {
        final currentAudio = playback.track.audio;
        final tracks = playback.tracks.audio;
        final maxHeight = MediaQuery.sizeOf(ctx).height * 0.75;

        return LiquidGlassSheetContainer(
          constraints: BoxConstraints(maxHeight: maxHeight),
          showDragHandle: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                child: Row(
                  children: [
                    const Icon(Icons.audiotrack_outlined, size: 20),
                    const SizedBox(width: 10),
                    Text(
                      'Audio Track',
                      style: AppTextStyle.headline
                          .of(context, emphasized: true),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ListTile(
                        leading: const Icon(Icons.auto_awesome),
                        title: const Text('Auto'),
                        trailing: currentAudio.id == 'auto'
                            ? Icon(Icons.check, color: colorScheme.primary)
                            : null,
                        onTap: () {
                          notifier.setAudioTrack(AudioTrack.auto());
                          Navigator.pop(ctx);
                        },
                      ),
                      ...tracks.map((track) {
                        final isSelected = currentAudio.id == track.id;
                        final label =
                            track.title ?? track.language ?? 'Track ${track.id}';
                        final subtitle = [
                          if (track.language != null && track.title != null)
                            track.language!,
                          if (track.channels != null) '${track.channels} ch',
                          if (track.codec != null) track.codec!,
                        ].join(' • ');

                        return ListTile(
                          leading: const Icon(Icons.volume_up_outlined),
                          title: Text(label),
                          subtitle:
                              subtitle.isNotEmpty ? Text(subtitle) : null,
                          trailing: isSelected
                              ? Icon(Icons.check, color: colorScheme.primary)
                              : null,
                          onTap: () {
                            notifier.setAudioTrack(track);
                            Navigator.pop(ctx);
                          },
                        );
                      }),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    ).whenComplete(() {
      if (mounted) _startHideTimer();
    });
  }
}

class _PlayerControlsTimelineBar extends ConsumerStatefulWidget {
  final Color tint;
  final VoidCallback onScrubStart;
  final VoidCallback onScrubEnd;
  final String Function(Duration) formatDuration;

  const _PlayerControlsTimelineBar({
    required this.tint,
    required this.onScrubStart,
    required this.onScrubEnd,
    required this.formatDuration,
  });

  @override
  ConsumerState<_PlayerControlsTimelineBar> createState() =>
      _PlayerControlsTimelineBarState();
}

class _PlayerControlsTimelineBarState
    extends ConsumerState<_PlayerControlsTimelineBar> {
  double? _scrubbingValue;

  @override
  Widget build(BuildContext context) {
    final (pos, dur) = ref.watch(
      playbackProvider.select((s) => (s.position, s.duration)),
    );
    final notifier = ref.read(playbackProvider.notifier);
    final colorScheme = Theme.of(context).colorScheme;

    final progress = dur.inMilliseconds > 0
        ? (pos.inMilliseconds / dur.inMilliseconds).clamp(0.0, 1.0)
        : 0.0;

    return LiquidGlassBox(
      borderRadius: AppRadius.xl,
      tint: widget.tint,
      padding: const EdgeInsets.only(top: 4, bottom: 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Slider
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              activeTrackColor: colorScheme.primary,
              inactiveTrackColor: Colors.white24,
              thumbColor: Colors.white,
              trackHeight: 4,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
            ),
            child: Slider(
              value: _scrubbingValue ?? progress,
              onChangeStart: (_) {
                widget.onScrubStart();
              },
              onChanged: (val) {
                setState(() => _scrubbingValue = val);
              },
              onChangeEnd: (val) {
                final targetMs = (val * dur.inMilliseconds).toInt();
                notifier.seek(Duration(milliseconds: targetMs));
                setState(() => _scrubbingValue = null);
                widget.onScrubEnd();
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  widget.formatDuration(
                    _scrubbingValue != null && dur.inMilliseconds > 0
                        ? Duration(
                            milliseconds:
                                (_scrubbingValue! * dur.inMilliseconds).toInt(),
                          )
                        : pos,
                  ),
                  style: AppTextStyle.caption1
                      .of(context)
                      .copyWith(color: Colors.white70)
                      .toJetBrainsMono
                      .toTabular,
                ),
                Text(
                  widget.formatDuration(dur),
                  style: AppTextStyle.caption1
                      .of(context)
                      .copyWith(color: Colors.white70)
                      .toJetBrainsMono
                      .toTabular,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
