import 'package:flutter/services.dart';

import '../application/app_log.dart';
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
  Problem.invalidDrafter => strings.invalidDrafter,
  Problem.drafterUnavailable => strings.drafterUnavailable,
  Problem.audioUnavailable => strings.audioUnavailable,
  Problem.micPermissionDenied => strings.micPermissionDenied,
  Problem.speechUnavailable => strings.speechUnavailable,
  Problem.attestationFailed => strings.attestationFailed,
  Problem.proprietaryInvalid => strings.proprietaryInvalid,
  Problem.importFailed => strings.importFailed,
  Problem.installModelFirst when model != null => strings.installModelFirst(
    model,
  ),
  Problem.installModelFirst => strings.modelRequired,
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
  if (problem == null) {
    appLog('ui', 'Unexpected error', error: error);
  }
  final base = localizedProblem(strings, problem);
  if (error is AppProblem &&
      error.detail != null &&
      error.detail!.trim().isNotEmpty) {
    return '$base (${error.detail!.trim()})';
  }
  if (error is PlatformException &&
      problem != null &&
      error.message != null &&
      error.message!.trim().isNotEmpty) {
    return '$base (${error.message!.trim()})';
  }
  return base;
}
