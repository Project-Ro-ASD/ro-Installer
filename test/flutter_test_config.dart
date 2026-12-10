import 'dart:async';

import 'package:ro_installer/ui/methods/method_question.dart';

/// Every UI test sees the manual option, the way a build with `RO_MANUAL_V2`
/// has it. `manual_method_gate_test.dart` turns it off to check the default.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  showManualMethod = true;
  await testMain();
}
