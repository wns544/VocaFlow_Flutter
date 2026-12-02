import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vocaflow/study_keyboard.dart';

void main() {
  test('up opens details and down closes details', () {
    expect(
      studyDetailKeyboardCommandFor(LogicalKeyboardKey.arrowUp),
      StudyDetailKeyboardCommand.open,
    );
    expect(
      studyDetailKeyboardCommandFor(LogicalKeyboardKey.arrowDown),
      StudyDetailKeyboardCommand.close,
    );
    expect(
      studyDetailKeyboardCommandFor(LogicalKeyboardKey.arrowLeft),
      isNull,
    );
    expect(
      studyDetailKeyboardCommandFor(LogicalKeyboardKey.arrowRight),
      isNull,
    );
  });
}
