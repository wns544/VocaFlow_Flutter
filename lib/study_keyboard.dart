import 'package:flutter/services.dart';

enum StudyDetailKeyboardCommand { open, close }

StudyDetailKeyboardCommand? studyDetailKeyboardCommandFor(
    LogicalKeyboardKey key) {
  if (key == LogicalKeyboardKey.arrowUp) {
    return StudyDetailKeyboardCommand.open;
  }
  if (key == LogicalKeyboardKey.arrowDown) {
    return StudyDetailKeyboardCommand.close;
  }
  return null;
}
