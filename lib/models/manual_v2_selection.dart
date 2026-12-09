import 'manual_plan_v2.dart';
import 'manual_v2_luks.dart';
import 'manual_v2_validation.dart';

/// The manual v2 plan the user built and, once the helper admitted it, the
/// answer: the systems the plan erases (the list the user confirms and the
/// install repeats) and the systems fingerprint it was validated under. A new
/// object is made for every edit, so a stale validation can never be reused.
final class ManualV2Selection {
  ManualV2Selection(this.plan, {this.unsignedErased = const []});
  final ManualPlanV2 plan;

  /// Display only (phase 2a / G): numbers of erased partitions on which no
  /// file system was recognised (may be plain dm-crypt or VeraCrypt).
  final List<int> unsignedErased;
  ManualV2Validation? validation;
  String? validatedSystems;

  List<ManualV2ErasedSystem> get erasedSystems =>
      validation?.erasedSystems ?? const [];
  bool get eraseSystems => erasedSystems.isNotEmpty;

  /// D2: the helper said the kept ESP's old EFI/fedora is rewritten.
  bool get reusesEspFedora => validation?.reusesEspFedora ?? false;

  /// Phase 2a / F: the LUKS passphrase of a plan with encrypted rows (null
  /// otherwise). In memory only: never in the plan, the request, a log or
  /// the Summary; the install hands it to the helper as its own frame and
  /// disposes (zeroes) it afterwards.
  LuksPassphrase? passphrase;
}
