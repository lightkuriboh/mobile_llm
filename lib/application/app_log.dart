import 'dart:developer' as developer;

import 'package:flutter/foundation.dart' show kDebugMode;

/// Lightweight tagged diagnostic logger gated to debug builds so raw
/// exceptions, paths, or diagnostics never leak into release logcat.
void appLog(
  String scope,
  String message, {
  Object? error,
  StackTrace? stackTrace,
}) {
  if (!kDebugMode) return;
  developer.log(
    message,
    name: 'pocket.$scope',
    error: error,
    stackTrace: stackTrace,
  );
}
