import 'manual_plan_v2.dart';
import 'manual_v2_validation.dart';

/// The manual v2 plan the user built and, once the helper admitted it, the
/// answer: the systems the plan erases (the list the user confirms and the
/// install repeats) and the systems fingerprint it was validated under. A new
/// object is made for every edit, so a stale validation can never be reused.
final class ManualV2Selection {
  ManualV2Selection(this.plan);
  final ManualPlanV2 plan;
  ManualV2Validation? validation;
  String? validatedSystems;

  List<ManualV2ErasedSystem> get erasedSystems =>
      validation?.erasedSystems ?? const [];
  bool get eraseSystems => erasedSystems.isNotEmpty;

  /// D2: the helper said the kept ESP's old EFI/fedora is rewritten.
  bool get reusesEspFedora => validation?.reusesEspFedora ?? false;
}
