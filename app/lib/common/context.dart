import 'package:fensy/l10n/l10n.dart';
import 'package:flutter/material.dart';

export 'package:fensy/ui/context.dart';

extension AppContextExtension on BuildContext {
  AppLocalizations get appLocalizations =>
      AppLocalizations.maybeOf(this) ?? AppLocalizations();
}
