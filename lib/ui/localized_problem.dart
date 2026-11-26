import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../application/app_problem.dart';
import '../l10n/app_localizations.dart';

String localizedProblem(
  AppLocalizations strings,
  Problem? problem, {
  String? model,
  bool generating = false,
}) => switch (problem) {
  Problem.imageTooLarge => strings.imageTooLarge,
  Problem.imageReadFailed => strings.imageReadFailed,
  Problem.notEnoughSpace => strings.notEnoughSpace,
  Problem.verificationFailed => strings.verificationFailed,
  Problem.downloadFailed => strings.downloadFailed,
  Problem.invalidWeightFile => strings.invalidWeightFile,
  Problem.invalidLoraAdapter => strings.invalidLoraAdapter,
  Problem.loraUnavailable => strings.loraUnavailable,
  Problem.importFailed => strings.importFailed,
  Problem.installModelFirst when model != null => strings.installModelFirst(
    model,
  ),
  Problem.projectorRequired => strings.projectorRequired,
  Problem.promptTooLong => strings.promptTooLong,
  Problem.emptyAnswer => strings.emptyAnswer,
  _ => generating ? strings.generationFailed : strings.unexpectedError,
};

String localizedException(AppLocalizations strings, Object error) {
  final problem = switch (error) {
    AppProblem() => error.code,
    PlatformException() => Problem.fromCode(error.code),
    _ => null,
  };
  if (problem == null) debugPrint(error.toString());
  return localizedProblem(strings, problem);
}
