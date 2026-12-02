import 'package:better_keep/l10n/app_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_quill/flutter_quill.dart';

/// Locales intentionally exposed by Better Keep.
const List<Locale> betterKeepSupportedLocales = <Locale>[
  Locale('en'),
  Locale('ja'),
  Locale('ko'),
  Locale('id'),
  Locale('pt', 'BR'),
  Locale('tr'),
  Locale('zh'),
];

/// Localization delegates shared by the startup shell and the main app.
const List<LocalizationsDelegate<dynamic>> betterKeepLocalizationDelegates =
    <LocalizationsDelegate<dynamic>>[
      ...AppLocalizations.localizationsDelegates,
      FlutterQuillLocalizations.delegate,
    ];
