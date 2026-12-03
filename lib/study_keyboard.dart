import 'package:flutter/services.dart';

enum StudyDetailKeyboardCommand {
  open,
  close,
  previousKanji,
  nextKanji,
  searchTongHanja,
  searchNihongoKanji,
  searchNaverHanja,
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
  if (key == LogicalKeyboardKey.arrowLeft) {
    return StudyDetailKeyboardCommand.previousKanji;
  }
  if (key == LogicalKeyboardKey.arrowRight) {
    return StudyDetailKeyboardCommand.nextKanji;
  }
  if (key == LogicalKeyboardKey.keyQ) {
    return StudyDetailKeyboardCommand.searchTongHanja;
  }
  if (key == LogicalKeyboardKey.keyW) {
    return StudyDetailKeyboardCommand.searchNihongoKanji;
  }
  if (key == LogicalKeyboardKey.keyE) {
    return StudyDetailKeyboardCommand.searchNaverHanja;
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

int movedStudyDetailKanjiIndex({
  required int currentIndex,
  required int count,
  required int delta,
}) {
  if (count <= 0 || currentIndex < 0 || currentIndex >= count) {
    return currentIndex;
  }
  return (currentIndex + delta).clamp(0, count - 1);
}
