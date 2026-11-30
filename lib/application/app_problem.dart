/// Stable identifiers for errors saved in the transcript or returned by native platforms.
enum Problem {
  imageTooLarge,
  imageReadFailed,
  notEnoughSpace,
  verificationFailed,
  downloadFailed,
  invalidWeightFile,
  invalidLoraAdapter,
  loraUnavailable,
  invalidDrafter,
  drafterUnavailable,
  audioUnavailable,
  micPermissionDenied,
  speechUnavailable,
  attestationFailed,
  proprietaryInvalid,
  importFailed,
  installModelFirst,
  projectorRequired,
  promptTooLong,
  emptyAnswer;

  static Problem? fromCode(String? code) => values.asNameMap()[code];
}

class AppProblem implements Exception {
  const AppProblem(this.code, [this.detail]);
  final Problem code;
  final String? detail;

  @override
  String toString() => detail == null ? code.name : '${code.name}: $detail';
}
