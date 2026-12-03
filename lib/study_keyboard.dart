import 'package:flutter/services.dart';

enum StudyDetailKeyboardCommand {
  open,
  close,
  askWord,
  askMeaningOrigin,
  askExamples,
  askKanji,
}

StudyDetailKeyboardCommand? studyDetailKeyboardCommandFor(
    LogicalKeyboardKey key) {
  if (key == LogicalKeyboardKey.arrowUp) {
    return StudyDetailKeyboardCommand.open;
  }
  if (key == LogicalKeyboardKey.arrowDown) {
    return StudyDetailKeyboardCommand.close;
  }
  if (key == LogicalKeyboardKey.digit1 ||
      key == LogicalKeyboardKey.numpad1) {
    return StudyDetailKeyboardCommand.askWord;
  }
  if (key == LogicalKeyboardKey.digit2 ||
      key == LogicalKeyboardKey.numpad2) {
    return StudyDetailKeyboardCommand.askMeaningOrigin;
  }
  if (key == LogicalKeyboardKey.digit3 ||
      key == LogicalKeyboardKey.numpad3) {
    return StudyDetailKeyboardCommand.askExamples;
  }
  if (key == LogicalKeyboardKey.digit4 ||
      key == LogicalKeyboardKey.numpad4) {
    return StudyDetailKeyboardCommand.askKanji;
  }
  return null;
}
