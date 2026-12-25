import 'package:flutter/widgets.dart';

enum ViewScopeAspect { size, isMobile, windowControls }

class ViewScope extends InheritedModel<ViewScopeAspect> {
  const ViewScope({
    super.key,
    required this.size,
    required this.isMobile,
    this.windowControls = Size.zero,
    required super.child,
  });

  final Size size;
  final bool isMobile;

  /// Caption controls the window draws over a page's top trailing corner.
  final Size windowControls;

  static Size sizeOf(BuildContext context) {
    try {
      final scope = InheritedModel.inheritFrom<ViewScope>(
        context,
        aspect: ViewScopeAspect.size,
      );
      if (scope != null) return scope.size;
    } catch (_) {}
    return MediaQuery.sizeOf(context);
  }

  static bool isMobileOf(BuildContext context, {bool listen = true}) {
    try {
      if (listen) {
        final scope = InheritedModel.inheritFrom<ViewScope>(
          context,
          aspect: ViewScopeAspect.isMobile,
        );
        if (scope != null) return scope.isMobile;
      } else {
        final scope = context.getInheritedWidgetOfExactType<ViewScope>();
        if (scope != null) return scope.isMobile;
      }
    } catch (_) {}
    return MediaQuery.sizeOf(context).width < 720;
  }

  static Size windowControlsOf(BuildContext context) {
    try {
      final scope = InheritedModel.inheritFrom<ViewScope>(
        context,
        aspect: ViewScopeAspect.windowControls,
      );
      if (scope != null) return scope.windowControls;
    } catch (_) {}
    return Size.zero;
  }

  @override
  bool updateShouldNotify(ViewScope oldWidget) =>
      size != oldWidget.size ||
      isMobile != oldWidget.isMobile ||
      windowControls != oldWidget.windowControls;

  @override
  bool updateShouldNotifyDependent(
    ViewScope oldWidget,
    Set<ViewScopeAspect> dependencies,
  ) => dependencies.any(
    (aspect) => switch (aspect) {
      ViewScopeAspect.size => size != oldWidget.size,
      ViewScopeAspect.isMobile => isMobile != oldWidget.isMobile,
      ViewScopeAspect.windowControls =>
        windowControls != oldWidget.windowControls,
    },
  );
}
