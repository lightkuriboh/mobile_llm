import 'package:flutter/widgets.dart';

enum AppLanguage {
  device,
  english,
  vietnamese;

  Locale? get locale => switch (this) {
    device => null,
    english => const Locale('en'),
    vietnamese => const Locale('vi'),
  };
}
