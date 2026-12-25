import 'dart:async';

import 'package:fensy/ui/color.dart';
import 'package:fensy/ui/context.dart';
import 'package:fensy/ui/inherited.dart';
import 'package:fensy/ui/navigator.dart';
import 'package:flutter/material.dart';

import 'sheet_navigator.dart';
import 'side_sheet.dart';
import 'snap_sheet.dart';

@immutable
class SheetProps {
  final Color? backgroundColor;

  final List<double> detents;

  const SheetProps({this.backgroundColor, this.detents = snapSheetDetents});
}

@immutable
class ExtendProps {
  final bool forceFull;

  const ExtendProps({this.forceFull = false});
}

enum SheetType {
  page,
  bottomSheet,
  sideSheet,
  formSheet;

  bool get isCompact => this == bottomSheet || this == formSheet;
}

const stackedSheetPeek = 14.0;

/// Flutter's Cupertino sheet measured this on iOS 18.
const stackedSheetScale = 1 - 0.0835;

Future<T?> showSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  SheetProps props = const SheetProps(),
}) {
  if (context.isMobileView) {
    return _showBottomSheet<T>(context, builder: builder, props: props);
  }
  return _showSideSheet<T>(
    context,
    backgroundColor: props.backgroundColor,
    builder: builder,
  );
}

Future<T?> _showBottomSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  required SheetProps props,
}) {
  final navigator = sheetNavigatorOf(context);
  return navigator.push(
    SnapSheetRoute<T>(
      builder: (sheetContext, _) => builder(sheetContext),
      detents: props.detents,
      fitsContent: true,
      sheetBarrierColor: context.colorScheme.modalScrim,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    ),
  );
}

Future<T?> _showSideSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  Color? backgroundColor,
}) {
  return showModalSideSheet<T>(
    context: context,
    backgroundColor: backgroundColor,
    barrierColor: context.colorScheme.modalScrim,
    builder: (sheetContext) {
      return SheetProvider(
        type: SheetType.sideSheet,
        child: builder(sheetContext),
      );
    },
  );
}

Future<T?> showExtend<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  ExtendProps props = const ExtendProps(),
}) {
  final isMobile = context.isMobileView;
  return switch (isMobile || props.forceFull) {
    true => BaseNavigator.push(
      context,
      SheetProvider(type: SheetType.page, child: builder(context)),
    ),
    false => _showSideSheet<T>(context, builder: builder),
  };
}
