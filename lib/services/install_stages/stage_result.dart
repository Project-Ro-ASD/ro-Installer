/// Her kurulum aşamasının döndürdüğü sonuç nesnesi.
///
/// [success] aşamanın başarıyla tamamlanıp tamamlanmadığını belirtir.
/// [message] aşama hakkında kısa açıklama veya hata mesajı içerir.
class StageResult {
  const StageResult({required this.success, this.message = '', this.code});

  final bool success;
  final String message;

  /// A failure with its own primary error instead of `STAGE_<n>_FAILED`
  /// (observability catalogue only), e.g. SHRINK_REFUSED.
  final String? code;

  /// Başarılı sonuç oluşturur.
  factory StageResult.ok([String message = '']) =>
      StageResult(success: true, message: message);

  /// Başarısız sonuç oluşturur.
  factory StageResult.fail(String message, {String? code}) =>
      StageResult(success: false, message: message, code: code);
}
