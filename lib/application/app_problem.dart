/// Stable identifiers for errors saved in the transcript or returned by Android.
enum Problem {
  imageTooLarge,
  imageReadFailed,
  notEnoughSpace,
  verificationFailed,
  downloadFailed,
  invalidWeightFile,
  invalidLoraAdapter,
  loraUnavailable,
  importFailed,
  installModelFirst,
  projectorRequired,
  promptTooLong,
  emptyAnswer;

  static Problem? fromCode(String? code) => values.asNameMap()[code];
}

class AppProblem implements Exception {
  const AppProblem(this.code);
  final Problem code;

  @override
  String toString() => code.name;
}
