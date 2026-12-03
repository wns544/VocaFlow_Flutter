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
      StudyDetailKeyboardCommand.previousKanji,
    );
    expect(
      studyDetailKeyboardCommandFor(LogicalKeyboardKey.arrowRight),
      StudyDetailKeyboardCommand.nextKanji,
    );
  });

  test('Q W E open the three kanji dictionaries', () {
    expect(
      studyDetailKeyboardCommandFor(LogicalKeyboardKey.keyQ),
      StudyDetailKeyboardCommand.searchTongHanja,
    );
    expect(
      studyDetailKeyboardCommandFor(LogicalKeyboardKey.keyW),
      StudyDetailKeyboardCommand.searchNihongoKanji,
    );
    expect(
      studyDetailKeyboardCommandFor(LogicalKeyboardKey.keyE),
      StudyDetailKeyboardCommand.searchNaverHanja,
    );
  });

  test('kanji navigation stops safely at both ends', () {
    expect(
      movedStudyDetailKanjiIndex(currentIndex: 0, count: 2, delta: -1),
      0,
    );
    expect(
      movedStudyDetailKanjiIndex(currentIndex: 0, count: 2, delta: 1),
      1,
    );
    expect(
      movedStudyDetailKanjiIndex(currentIndex: 1, count: 2, delta: 1),
      1,
    );
    expect(
      movedStudyDetailKanjiIndex(currentIndex: -1, count: 2, delta: 1),
      -1,
    );
  });

  test('number row and numpad 1 to 4 select ChatGPT actions', () {
    final expected = [
      StudyDetailKeyboardCommand.askWord,
      StudyDetailKeyboardCommand.askMeaningOrigin,
      StudyDetailKeyboardCommand.askExamples,
      StudyDetailKeyboardCommand.askKanji,
    ];
    final numberRow = [
      LogicalKeyboardKey.digit1,
      LogicalKeyboardKey.digit2,
      LogicalKeyboardKey.digit3,
      LogicalKeyboardKey.digit4,
    ];
    final numpad = [
      LogicalKeyboardKey.numpad1,
      LogicalKeyboardKey.numpad2,
      LogicalKeyboardKey.numpad3,
      LogicalKeyboardKey.numpad4,
    ];

    for (var index = 0; index < expected.length; index++) {
      expect(studyDetailKeyboardCommandFor(numberRow[index]), expected[index]);
      expect(studyDetailKeyboardCommandFor(numpad[index]), expected[index]);
    }
  });
}
