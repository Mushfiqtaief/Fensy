import 'dart:async';
import 'dart:io';

import 'package:fensy/common/context.dart';
import 'package:fensy/core/mihomo_controller.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:window/window.dart';

const double kHeaderHeight = 36.0;
const double pinIconSize = 14.0;

Size getCaptionButtonSize(double height) => Size(height * 1.25, height);

@immutable
class WindowCaptionState {
  const WindowCaptionState({
    this.isPinned = false,
    this.isMaximized = false,
    this.isFullScreen = false,
  });

  final bool isPinned;
  final bool isMaximized;
  final bool isFullScreen;

  WindowCaptionState copyWith({
    bool? isPinned,
    bool? isMaximized,
    bool? isFullScreen,
  }) {
    return WindowCaptionState(
      isPinned: isPinned ?? this.isPinned,
      isMaximized: isMaximized ?? this.isMaximized,
      isFullScreen: isFullScreen ?? this.isFullScreen,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is WindowCaptionState &&
        other.isPinned == isPinned &&
        other.isMaximized == isMaximized &&
        other.isFullScreen == isFullScreen;
  }

  @override
  int get hashCode => Object.hash(isPinned, isMaximized, isFullScreen);
}

class WindowCaptionController extends ValueNotifier<WindowCaptionState>
    with WindowListener {
  WindowCaptionController() : super(const WindowCaptionState()) {
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      desktopWindow.addListener(this);
      unawaited(_syncFromWindow());
    }
  }

  bool _disposed = false;

  Future<void> _syncFromWindow() async {
    try {
      final states = await Future.wait<bool>([
        desktopWindow.isAlwaysOnTop(),
        desktopWindow.isMaximized(),
        desktopWindow.isFullScreen(),
      ]);
      _set(
        WindowCaptionState(
          isPinned: states[0],
          isMaximized: states[1],
          isFullScreen: states[2],
        ),
      );
    } catch (_) {}
  }

  void _set(WindowCaptionState state) {
    if (_disposed) return;
    value = state;
  }

  @override
  void onWindowMaximize() {
    super.onWindowMaximize();
    _set(value.copyWith(isMaximized: true));
  }

  @override
  void onWindowUnmaximize() {
    super.onWindowUnmaximize();
    _set(value.copyWith(isMaximized: false));
  }

  @override
  void onWindowEnterFullScreen() {
    super.onWindowEnterFullScreen();
    _set(value.copyWith(isFullScreen: true));
  }

  @override
  void onWindowLeaveFullScreen() {
    super.onWindowLeaveFullScreen();
    _set(value.copyWith(isFullScreen: false));
  }

  Future<void> toggleMaximized() async {
    try {
      if (await desktopWindow.isFullScreen()) {
        await desktopWindow.setFullScreen(false);
      } else if (await desktopWindow.isMaximized()) {
        await desktopWindow.unmaximize();
      } else {
        await desktopWindow.maximize();
      }
    } catch (_) {}
  }

  Future<void> togglePin() async {
    try {
      final isPinned = await desktopWindow.isAlwaysOnTop();
      await desktopWindow.setAlwaysOnTop(!isPinned);
      _set(value.copyWith(isPinned: await desktopWindow.isAlwaysOnTop()));
    } catch (_) {}
  }

  @override
  void dispose() {
    _disposed = true;
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      desktopWindow.removeListener(this);
    }
    super.dispose();
  }
}

class WindowHeader extends StatefulWidget {
  const WindowHeader({super.key});

  @override
  State<WindowHeader> createState() => _WindowHeaderState();
}

class _WindowHeaderState extends State<WindowHeader> {
  final caption = WindowCaptionController();

  @override
  void dispose() {
    caption.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return WindowHeaderBar(
      height: kHeaderHeight,
      onDragStart: desktopWindow.startDragging,
      onDoubleTap: caption.toggleMaximized,
      actions: WindowHeaderActions(
        state: caption,
        onPin: caption.togglePin,
        onMinimize: desktopWindow.minimize,
        onMaximize: caption.toggleMaximized,
        onClose: () async {
          try {
            await MihomoController.instance.stop();
          } catch (_) {}
          exit(0);
        },
      ),
    );
  }
}

class WindowHeaderBar extends StatelessWidget {
  const WindowHeaderBar({
    super.key,
    required this.height,
    required this.onDragStart,
    required this.onDoubleTap,
    this.title,
    this.actions,
  });

  final double height;
  final VoidCallback onDragStart;
  final VoidCallback onDoubleTap;
  final Widget? title;
  final Widget? actions;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final chromeColor = colorScheme.chromeSurface;

    return Material(
      color: chromeColor,
      shape: Border(bottom: Divider.createBorderSide(context, width: 0.5)),
      child: SizedBox(
        height: height,
        child: Stack(
          alignment: AlignmentDirectional.center,
          children: [
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onPanStart: (_) => onDragStart(),
                onDoubleTap: onDoubleTap,
                child: const ColoredBox(color: Colors.transparent),
              ),
            ),
            if (title != null)
              Positioned.fill(
                child: IgnorePointer(child: Center(child: title)),
              ),
            if (actions != null)
              Positioned(
                top: 0,
                bottom: 0,
                right: 0,
                child: actions!,
              ),
          ],
        ),
      ),
    );
  }
}

class WindowHeaderActions extends StatelessWidget {
  const WindowHeaderActions({
    super.key,
    required this.state,
    required this.onPin,
    required this.onMinimize,
    required this.onMaximize,
    required this.onClose,
  });

  final ValueListenable<WindowCaptionState> state;
  final VoidCallback onPin;
  final VoidCallback onMinimize;
  final VoidCallback onMaximize;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final buttonSize = getCaptionButtonSize(kHeaderHeight);

    return ValueListenableBuilder(
      valueListenable: state,
      builder: (_, state, _) {
        final (maximizeGlyph, maximizeTooltip) = switch (state) {
          WindowCaptionState(isFullScreen: true) => (
            CaptionGlyph.restore,
            context.appLocalizations.exitFullScreen,
          ),
          WindowCaptionState(isMaximized: true) => (
            CaptionGlyph.restore,
            context.appLocalizations.unmaximize,
          ),
          _ => (CaptionGlyph.maximize, context.appLocalizations.maximize),
        };

        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: buttonSize.width,
              child: IconButton(
                tooltip: state.isPinned
                    ? context.appLocalizations.unpinWindow
                    : context.appLocalizations.pinWindow,
                style: IconButton.styleFrom(
                  minimumSize: buttonSize,
                  maximumSize: buttonSize,
                  shape: const CircleBorder(),
                  padding: EdgeInsets.zero,
                ),
                onPressed: onPin,
                icon: AnimatedGlyph(
                  glyph: AppGlyphs.pin,
                  filled: state.isPinned,
                ),
              ),
            ),
            SizedBox(
              width: buttonSize.width,
              child: IconButton(
                tooltip: context.appLocalizations.minimize,
                style: IconButton.styleFrom(
                  minimumSize: buttonSize,
                  maximumSize: buttonSize,
                  shape: AppShape.none,
                  padding: EdgeInsets.zero,
                ),
                onPressed: onMinimize,
                icon: const CaptionIcon(CaptionGlyph.minimize),
              ),
            ),
            SizedBox(
              width: buttonSize.width,
              child: IconButton(
                tooltip: maximizeTooltip,
                style: IconButton.styleFrom(
                  minimumSize: buttonSize,
                  maximumSize: buttonSize,
                  shape: AppShape.none,
                  padding: EdgeInsets.zero,
                ),
                onPressed: onMaximize,
                icon: CaptionIcon(maximizeGlyph),
              ),
            ),
            SizedBox(
              width: buttonSize.width,
              child: IconButton(
                tooltip: context.appLocalizations.close,
                style: ButtonStyle(
                  minimumSize: WidgetStatePropertyAll(buttonSize),
                  maximumSize: WidgetStatePropertyAll(buttonSize),
                  shape: const WidgetStatePropertyAll(AppShape.none),
                  padding: const WidgetStatePropertyAll(EdgeInsets.zero),
                  backgroundColor: WidgetStateProperty.resolveWith((states) {
                    final active = states.contains(WidgetState.hovered) ||
                        states.contains(WidgetState.pressed);
                    return active ? colorScheme.error : null;
                  }),
                  foregroundColor: WidgetStateProperty.resolveWith((states) {
                    final active = states.contains(WidgetState.hovered) ||
                        states.contains(WidgetState.pressed);
                    return active ? colorScheme.onError : colorScheme.onSurface;
                  }),
                ),
                onPressed: onClose,
                icon: const CaptionIcon(CaptionGlyph.close),
              ),
            ),
          ],
        );
      },
    );
  }
}

class WindowHeaderContainer extends StatelessWidget {
  const WindowHeaderContainer({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) {
      return child;
    }

    return Overlay(
      initialEntries: [
        OverlayEntry(
          builder: (context) => Column(
            children: [
              const RepaintBoundary(child: WindowHeader()),
              Expanded(child: child),
            ],
          ),
        ),
      ],
    );
  }
}
