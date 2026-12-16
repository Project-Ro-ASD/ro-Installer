import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/ui/install/install_lines.dart';

void main() {
  test('engine stages map to the seven user stages', () {
    expect(
      [for (var i = 0; i < 10; i++) userStageOf(i)],
      [
        0, 1, 1, 2, 3, 3, 4, 5, 6, 6, //
      ],
    );
    expect(installUserStages, 7);
  });
}
