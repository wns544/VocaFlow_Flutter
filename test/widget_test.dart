// This is a basic Flutter widget test.
//
// To perform an interaction with a widget in your test, use the WidgetTester
// utility in the flutter_test package. For example, you can send tap and scroll
// gestures. You can also use WidgetTester to find child widgets in the widget
// tree, read text, and verify that the values of widget properties are correct.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:vocaflow/main.dart';
import 'package:vocaflow/kanji_lookup.dart';
import 'package:vocaflow/models.dart';
import 'package:vocaflow/store.dart';
import 'package:vocaflow/study_speech.dart';
import 'package:vocaflow/card_sync.dart';

void main() {
  testWidgets('a delayed preference write cannot delay or duplicate study',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final book = await store.addBook('favorite', [
      Word(id: 701, term: 'first', reading: 'first', meaning: '첫째'),
      Word(id: 702, term: 'second', reading: 'second', meaning: '둘째'),
    ]);
    book.isFavorite = true;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: HomePage(store: store, refresh: () {})),
    ));
    await tester.tap(find.byKey(ValueKey('favorite-sessions-${book.id}')));
    await tester.pumpAndSettle();

    final releaseOldWrite = Completer<void>();
    final oldWrite = store.runLocalMutation(() => releaseOldWrite.future);
    final row = tester.widget<ListTile>(
      find.byKey(ValueKey('favorite-${book.id}-course-0-2')),
    );
    row.onTap!();
    row.onTap!();
    await tester.pump();
    expect(find.byType(CardStudyPage, skipOffstage: false), findsOneWidget);

    releaseOldWrite.complete();
    await oldWrite;
    await tester.pumpAndSettle();
    expect(find.byType(CardStudyPage, skipOffstage: false), findsOneWidget);
  });

  testWidgets('a delayed face save cannot bring back a swiped card',
      (tester) async {
    SharedPreferences.setMockInitialValues({'flipCard': false});
    final store = await VocaStore.load();
    final book = await store.addBook('face-save race', [
      Word(id: 901, term: 'alpha', reading: 'alpha', meaning: '첫째'),
      Word(id: 902, term: 'beta', reading: 'beta', meaning: '둘째'),
      Word(id: 903, term: 'gamma', reading: 'gamma', meaning: '셋째'),
    ]);
    final active = ActiveStudy(
      queueIds: const [901, 902, 903],
      queueBookIds: [book.id, book.id, book.id],
      total: 3,
      memorized: 0,
      reviewed: const [],
      revealed: false,
      sessionIndexes: const [],
      bookId: book.id,
    );
    final studyKey = store.activeStudyKey(active);
    final saved = (await store.saveActiveStudyFor(studyKey, active))!;
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(
        store: store,
        resume: saved,
      ),
    ));
    await tester.pumpAndSettle();

    final releaseFaceSave = Completer<void>();
    store.cloudChanges.beforeLearningStateChange = () => releaseFaceSave.future;
    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pump();
    await tester.drag(
        find.byKey(const ValueKey('study-card')), const Offset(0, -240));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('beta'), findsWidgets);

    releaseFaceSave.complete();
    await tester.pumpAndSettle();
    expect(find.text('alpha'), findsNothing);
    expect(find.text('beta'), findsWidgets);
    expect(store.getActiveStudyFor(studyKey)!.queueIds.first, 902);
    expect(book.words.first.correctCount + book.words.first.wrongCount, 1);
  });

  testWidgets('a delayed previous-round merge cannot rewind the active round',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final book = await store.addBook('round merge', [
      Word(id: 811, term: 'old', reading: 'old', meaning: '이전'),
      Word(id: 812, term: 'current', reading: 'current', meaning: '현재'),
    ]);
    final active = ActiveStudy(
      queueIds: const [812],
      queueBookIds: [book.id],
      total: 2,
      memorized: 1,
      reviewed: const ['current'],
      revealed: false,
      sessionIndexes: const [],
      bookId: book.id,
      roundNumber: 2,
      roundTotal: 1,
      roundCompleted: 0,
      startedAt: DateTime.utc(2026, 10, 22),
    );
    final key = store.activeStudyKey(active);
    final saved = (await store.saveActiveStudyFor(key, active))!;
    final baseline = await store.syncV2Snapshot();
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(store: store, resume: saved),
    ));
    await tester.pumpAndSettle();

    final vector = Map<String, dynamic>.from(saved.progress['vector'] as Map)
      ..['pc'] = 1;
    final previousRound = {
      ...saved.toJson(),
      'queueIds': [811, 812],
      'queueBookIds': [book.id, book.id],
      'roundNumber': 1,
      'roundTotal': 2,
      'roundCompleted': 0,
      'updatedAt': DateTime.utc(2026, 10, 22, 0, 1).toIso8601String(),
      'progress': {
        ...saved.progress,
        'id': 'pc:delayed-old-round',
        'device': 'pc',
        'vector': vector,
      },
    };
    await store.applySyncV2([
      {
        'schema': 2,
        'clock': (baseline['clock'] as int) + 1,
        'records': {
          'session/$key': {
            'clock': (baseline['clock'] as int) + 1,
            'device': 'pc',
            'value': {'active': previousRound, 'words': {}}
          }
        }
      }
    ]);
    await tester.pumpAndSettle();
    expect(find.text('old'), findsNothing);
    expect(find.text('current'), findsWidgets);
    expect(store.getActiveStudyFor(key)!.roundNumber, 2);
    expect(store.getActiveStudyFor(key)!.queueIds, [812]);
  });

  testWidgets(
      'merged session updates range and total without reauthoring on flip',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final book = await store.addBook(
        'range sync',
        List.generate(
            10,
            (i) => Word(
                id: i,
                term: 'term$i',
                reading: 'reading$i',
                meaning: 'meaning$i')));
    final initial = ActiveStudy(
        queueIds: [0, 1],
        queueBookIds: [book.id, book.id],
        total: 10,
        memorized: 0,
        reviewed: [],
        revealed: false,
        sessionIndexes: [],
        bookId: book.id,
        rangeStart: 0,
        rangeEnd: 10);
    final key = store.activeStudyKey(initial);
    final saved = (await store.saveActiveStudyFor(key, initial))!;
    final baseline = await store.syncV2Snapshot();
    await tester.pumpWidget(
        MaterialApp(home: CardStudyPage(store: store, resume: saved)));
    await tester.pumpAndSettle();
    final vector = Map<String, dynamic>.from(saved.progress['vector'] as Map)
      ..['pc'] = 1;
    final incoming = {
      ...saved.toJson(),
      'queueIds': [6, 7],
      'total': 5,
      'memorized': 3,
      'rangeStart': 5,
      'rangeEnd': 10,
      'updatedAt': '2020-01-01T00:00:00Z',
      'progress': {
        ...saved.progress,
        'id': 'pc:after-observing-phone',
        'device': 'pc',
        'vector': vector
      }
    };
    await store.applySyncV2([
      {
        'schema': 2,
        'clock': (baseline['clock'] as int) + 1,
        'records': {
          'session/$key': {
            'clock': (baseline['clock'] as int) + 1,
            'device': 'pc',
            'value': {'active': incoming, 'words': {}}
          }
        }
      }
    ]);
    await tester.pumpAndSettle();
    expect(store.getActiveStudyFor(key)!.rangeStart, 5);
    expect(find.textContaining('No.5~10'), findsOneWidget,
        reason: tester
            .widgetList<Text>(find.byType(Text))
            .map((w) => w.data ?? '')
            .join('|'));
    expect(find.text('term6'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pumpAndSettle();
    final after = await store.syncV2Snapshot();
    expect(
        after['records']['session/$key']['value']['active']['progress']['id'],
        'pc:after-observing-phone');
    expect(store.getActiveStudyFor(key)!.total, 5);
    expect(store.getActiveStudyFor(key)!.rangeStart, 5);
    expect(store.getActiveStudyFor(key)!.memorized, 3);
  });
  testWidgets('remote deletion skips current card without a learning decision',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final book = await store.addBook('delete test', [
      Word(id: 991, term: 'first', reading: 'first', meaning: '첫째'),
      Word(id: 992, term: 'second', reading: 'second', meaning: '둘째')
    ]);
    for (final op in store.cardChanges.pending) {
      await store.cardChanges.acknowledge(op);
    }
    await tester.pumpWidget(MaterialApp(
        home: CardStudyPage(
      store: store,
      words: book.words.toList(),
      bookId: book.id,
      useSavedResume: false,
    )));
    await tester.pumpAndSettle();
    expect(find.text('first'), findsWidgets);
    await store.mergeCardBooks([
      CardBookSnapshot(book: {
        'id': book.id,
        'name': book.name,
        'wordOrder': [992]
      }, cards: [
        book.words.last.toJson(),
        {'id': 991, 'deleted': true}
      ], changeNumber: 1)
    ]);
    await tester.pumpAndSettle();
    expect(find.text('first'), findsNothing);
    expect(find.text('second'), findsWidgets);
    expect(store.resolveCard(book.id, 992)!.correctCount, 0);
    expect(store.resolveCard(book.id, 992)!.wrongCount, 0);
    expect(store.cardChanges.pending, isEmpty);
  });
  testWidgets(
      'editing meaning preserves a reading received while editor is open',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final book = await store.addBook(
        '편집 검증', [Word(id: 991, term: 'つくづく', reading: 'old', meaning: '절실히')]);
    for (final op in store.cardChanges.pending) {
      await store.cardChanges.acknowledge(op);
    }
    await tester.pumpWidget(
        MaterialApp(home: CardStudyPage(store: store, words: book.words)));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.edit_outlined));
    await tester.pumpAndSettle();
    // Simulate the canonical card being refreshed by another device while
    // the input controllers still contain the values from opening the sheet.
    store.resolveCard(book.id, 991)!.reading = 'つくづく';
    await tester.enterText(find.byKey(const ValueKey('word-meaning')), '뼈저리게');
    await tester.tap(find.text('저장'));
    await tester.pumpAndSettle();
    expect(store.resolveCard(book.id, 991)!.reading, 'つくづく');
    expect(store.cardChanges.pending.single.fields, {'meaning': '뼈저리게'});
  });
  test('startup sync returns control when the web deadline expires', () async {
    final neverCompletes = Completer<bool>();

    final result = await waitForStartupSync(
      neverCompletes.future,
      timeout: const Duration(milliseconds: 1),
    );

    expect(result, isFalse);
  });

  test('startup sync preserves a completed result', () async {
    expect(
      await waitForStartupSync(Future<bool>.value(true)),
      isTrue,
    );
  });

  testWidgets('question template editor saves on a narrow phone',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('설정'));
    await tester.pumpAndSettle();
    final setting = find.byKey(const ValueKey('chatgpt-prompt-setting'));
    await tester.scrollUntilVisible(setting, 250,
        scrollable: find.byType(Scrollable).last);
    await tester.ensureVisible(setting);
    await tester.pumpAndSettle();
    await tester.tap(setting);
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const ValueKey('chatgpt-word-template')), '{{단어}} 설명해줘');
    final kanji = find.byKey(const ValueKey('chatgpt-kanji-template'));
    await tester.ensureVisible(kanji);
    await tester.tap(kanji);
    await tester.enterText(kanji, '{{한자}} 설명해줘');
    await tester.tap(find.byKey(const ValueKey('save-chatgpt-prompts')));
    await tester.pumpAndSettle();
    expect((await VocaStore.load()).chatGptWordPromptTemplate, '{{단어}} 설명해줘');
    expect((await VocaStore.load()).chatGptKanjiPromptTemplate, '{{한자}} 설명해줘');
    expect(tester.takeException(), isNull);
  });
  testWidgets('resumed round retains seventy unknown cards in next round',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final words = List.generate(
        100,
        (i) => Word(
            id: 88000 + i, term: 'card$i', reading: '', meaning: 'meaning$i'));
    final book = await store.addBook('resume regression', words);
    await store.saveActiveStudy(
        ActiveStudy(
          queueIds: words.skip(96).map((w) => w.id).toList(),
          queueBookIds: List.filled(4, book.id),
          total: 100,
          memorized: 26,
          reviewed: const [],
          revealed: false,
          sessionIndexes: const [],
          bookId: book.id,
          roundNumber: 1,
          roundTotal: 100,
          roundCompleted: 96,
          seenWordIds: words.take(96).map((w) => w.id).toList(),
          roundUnknownIds: words.take(70).map((w) => w.id).toList(),
          roundUnknownBookIds: List.filled(70, book.id),
        ),
        markCloudChange: false);
    final reloaded = await VocaStore.load();
    final resume = reloaded.activeStudy!;
    expect(resume.roundUnknownIds, hasLength(70));
    expect(resume.seenWordIds, hasLength(96));
    expect(reloaded.resolveActiveWords(resume), hasLength(4));
    await tester.pumpWidget(MaterialApp(
        home: CardStudyPage(
      store: reloaded,
      resume: resume,
      decisionWriter: (_, __) async {},
    )));
    await tester.pumpAndSettle();
    expect(find.text('96 / 100'), findsOneWidget);
    expect(find.byKey(const ValueKey('study-book-context')), findsOneWidget);
    expect(find.text('resume regression'), findsOneWidget);
    expect(find.text('복습'), findsNothing);
    for (var i = 0; i < 4; i++) {
      final gesture = await tester.startGesture(
          tester.getCenter(find.byKey(const ValueKey('study-card'))));
      await gesture.moveBy(const Offset(0, 120));
      await gesture.moveBy(const Offset(0, 120));
      await gesture.up();
      await tester.pumpAndSettle();
    }
    expect(find.textContaining('보류 74개'), findsOneWidget);
    await tester.tap(find.text('보류 단어 다시 보기'));
    await tester.pumpAndSettle();
    expect(find.text('0 / 74'), findsOneWidget);
    expect((await VocaStore.load()).activeStudy!.roundNumber, 2);
  });

  testWidgets('revealed study card searches other books by meaning for links',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final source = await store.addBook('source', [
      Word(
        id: 89101,
        term: 'sourceword',
        reading: '',
        meaning: '시작',
        explanation: '연결 버튼이 가려지면 안 됩니다.',
      ),
    ]);
    final other = await store.addBook('other book', [
      Word(id: 89102, term: 'targetword', reading: '', meaning: '검색단서'),
    ]);
    await tester.pumpWidget(MaterialApp(
        home: CardStudyPage(
      store: store,
      words: source.words,
      bookId: source.id,
    )));
    await tester.pumpAndSettle();
    expect(find.byTooltip('단어 연결'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pumpAndSettle();
    expect(find.byTooltip('단어 연결'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('card-related-words')));
    await tester.pumpAndSettle();
    expect(find.textContaining('그룹 전체에서 제외'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '검색단서');
    await tester.pumpAndSettle();
    expect(find.text('targetword'), findsOneWidget);
    await tester.tap(find.text('targetword'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.link), findsOneWidget);

    Navigator.of(tester.element(find.text('관련 단어 연결'))).pop();
    await tester.pumpAndSettle();
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(
        store: store,
        words: other.words,
        bookId: other.id,
        useSavedResume: false,
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pumpAndSettle();
    expect(find.textContaining('sourceword'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('study header identifies the current book and session',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final book = await store.addBook('아주 긴 이름의 테스트 단어장', [
      Word(id: 89110, term: '確認', reading: 'かくにん', meaning: '확인'),
    ]);
    await tester.pumpWidget(MaterialApp(
        home: CardStudyPage(
      store: store,
      words: book.words,
      bookId: book.id,
      useSavedResume: false,
    )));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('study-book-context')), findsOneWidget);
    expect(find.text('아주 긴 이름의 테스트 단어장'), findsOneWidget);
    expect(find.byKey(const ValueKey('study-session-context')), findsOneWidget);
    expect(find.text('복습'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('restored detached card still shows its related-word control',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    await store.addBook('source', [
      Word(id: 89111, term: '復習', reading: 'ふくしゅう', meaning: '복습'),
    ]);
    // Restores can hand the card route a newly created Word instance instead
    // of the object in the book. It must still resolve its source book.
    final restoredCopy =
        Word(id: 89111, term: '復習', reading: 'ふくしゅう', meaning: '복습');
    await tester.pumpWidget(MaterialApp(
        home: CardStudyPage(
      store: store,
      words: [restoredCopy],
      bookId: null,
    )));
    await tester.pumpAndSettle();
    expect(find.byTooltip('단어 연결'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pumpAndSettle();
    expect(find.byTooltip('단어 연결'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('card-related-words')));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('account resume ignores selected book and opens saved card',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final selected = store.quickBook;
    final recent = await store.addBook('최근 단어장', [
      Word(id: 99001, term: '最近', reading: 'さいきん', meaning: '최근'),
    ]);
    await store.saveActiveStudy(ActiveStudy(
      queueIds: [99001],
      total: 1,
      memorized: 0,
      reviewed: const [],
      revealed: true,
      sessionIndexes: const [],
      bookId: recent.id,
    ));
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
      body: HomePage(store: store, refresh: () {}),
    )));
    await tester.pumpAndSettle();
    expect(store.quickBook.id, selected.id);
    expect(find.text('최근 단어장'), findsOneWidget);
    expect(find.text('이어서 하기'), findsOneWidget);
    expect(find.byKey(const ValueKey('home-account-resume')), findsNothing);
    expect(find.byKey(const ValueKey('home-action-study')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('home-action-study')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('study-card')), findsOneWidget);
    final opened = tester.widget<CardStudyPage>(find.byType(CardStudyPage));
    expect(opened.resume!.bookId, recent.id);
    expect(opened.resume!.queueIds, [99001]);
    expect(opened.resume!.revealed, isTrue);
  });

  setUp(() => shuffleNewStudyQueues = false);

  test('study speech selects a language from the word text', () {
    expect(studySpeechLanguage('遺跡'), 'ja-JP');
    expect(studySpeechLanguage('안녕하세요'), 'ko-KR');
    expect(studySpeechLanguage('resilience'), 'en-US');
    final japaneseRequest = studySpeechRequestForWord(
      term: '肯定',
      reading: 'こうてい',
    );
    expect(japaneseRequest.text, 'こうてい');
    expect(japaneseRequest.language, StudySpeechLanguage.japanese);

    final englishRequest = studySpeechRequestForWord(
      term: 'resilience',
      reading: '',
    );
    expect(englishRequest.text, 'resilience');
    expect(englishRequest.language, StudySpeechLanguage.english);
  });

  test('review cards return after a spacious run of new cards', () {
    final indexes = List.generate(
      100,
      (seed) => reviewReinsertIndex(49, freshCards: 49, random: Random(seed)),
    );
    expect(indexes.every((index) => index >= 12 && index <= 18), isTrue);
    expect(indexes, isNot(contains(49)));
    expect(
      reviewReinsertIndex(49, freshCards: 8, random: Random(1)),
      inInclusiveRange(8, 13),
    );
    expect(
      reviewReinsertIndex(5, freshCards: 5, random: Random(1)),
      inInclusiveRange(4, 5),
    );
    expect(reviewReinsertIndex(2, freshCards: 2, random: Random(1)), 2);
    expect(reviewReinsertIndex(1, freshCards: 1, random: Random(1)), 1);
    expect(reviewReinsertIndex(0, random: Random(1)), 0);
  });
  tearDown(() => shuffleNewStudyQueues = true);

  test('new study queues are shuffled without losing words', () {
    final original = List.generate(30, (index) => index);
    final shuffled = shuffledStudyQueue(original, random: Random(42));

    expect(shuffled.toSet(), original.toSet());
    expect(shuffled, isNot(orderedEquals(original)));
  });

  test('next round does not reopen with its previous final card', () {
    final cards = [1, 2, 3, 4];
    for (var seed = 0; seed < 100; seed++) {
      final shuffled = shuffledNextRound(cards, 1, random: Random(seed));
      expect(shuffled.toSet(), cards.toSet());
      expect(shuffled.first, isNot(1));
    }
    expect(shuffledNextRound([1], 1, random: Random(1)), [1]);
  });

  testWidgets('home screen loads', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    expect(find.text('오늘도 단어 정복 💪'), findsNothing);
    expect(find.text('오늘'), findsOneWidget);
    expect(find.text('즐겨찾기 단어장'), findsOneWidget);
    expect(find.textContaining('즐겨찾기한 단어장이 없습니다.'), findsOneWidget);
  });

  testWidgets('startup waits for Firebase initialization before opening study',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final firebase = Completer<bool>();

    await tester
        .pumpWidget(VocaFlowApp(firebaseInitialization: firebase.future));
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('클라우드 학습 기록 확인 중…'), findsOneWidget);
    expect(firebase.isCompleted, isFalse);
    firebase.complete(false);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();

    expect(find.text('오늘'), findsOneWidget);
  });
  testWidgets('cold start restores the last main tab',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({'lastMainTab': 2});

    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    expect(
        tester
            .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
            .currentIndex,
        3);
  });

  testWidgets('creates a word book from the add dialog',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    await tester.tap(find.text('단어장'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    await tester.tap(find.text('새 단어장 만들기'));
    await tester.pumpAndSettle();

    await tester.enterText(
        find.byKey(const ValueKey('text-input-dialog')), '여행 영어');
    await tester.tap(find.text('저장'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('여행 영어'), findsOneWidget);
  });

  testWidgets('study card flips and follows an upward swipe',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('home-action-study')));
    await tester.pumpAndSettle();

    final card = find.byKey(const ValueKey('study-card'));
    expect(find.byKey(const ValueKey('next-study-card')), findsOneWidget);
    expect(find.byKey(const ValueKey('copy-word')), findsWidgets);
    await tester.tap(card);
    await tester.pumpAndSettle();
    expect(find.text('덧없는, 순간적인'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.edit_outlined));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const ValueKey('word-meaning')), '수정된 뜻\n두 번째 줄');
    await tester.tap(find.text('저장'));
    await tester.pumpAndSettle();
    expect(find.text('수정된 뜻\n두 번째 줄'), findsOneWidget);

    final gesture = await tester.startGesture(tester.getCenter(card));
    await gesture.moveBy(const Offset(0, -50));
    await gesture.moveBy(const Offset(0, -30));
    await tester.pump();
    final background = tester.widget<AnimatedContainer>(
        find.byKey(const ValueKey('study-card-background')));
    final surface = tester
        .widget<Transform>(find.byKey(const ValueKey('study-card-surface')));
    expect((background.decoration as BoxDecoration).color, isNot(Colors.white));
    expect(surface.alignment, Alignment.center);

    await gesture.moveBy(const Offset(0, -80));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('resilience'), findsOneWidget);
  });

  testWidgets('study card follows a diagonal touch with limited rotation',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('home-action-study')));
    await tester.pumpAndSettle();

    final card = find.byKey(const ValueKey('study-card'));
    final gesture = await tester
        .startGesture(tester.getCenter(card) + const Offset(70, -80));
    await gesture.moveBy(const Offset(25, -30));
    await gesture.moveBy(const Offset(25, -30));
    await tester.pump();

    final surface = tester
        .widget<Transform>(find.byKey(const ValueKey('study-card-surface')));
    final matrix = surface.transform;
    expect(matrix.storage[12], greaterThan(10));
    expect(matrix.storage[13], lessThan(-10));
    expect(matrix.storage[1].abs(), greaterThan(0.001));
    expect(matrix.storage[1].abs(), lessThan(0.09));

    await gesture.up();
    await tester.pumpAndSettle();
  });

  testWidgets('warm resume keeps the exact study card and revealed face',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(resumeSnapshotChannel, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(resumeSnapshotChannel, null));
    final store = (await tester.runAsync(VocaStore.load))!;
    final word =
        Word(id: 9150, term: 'resume', reading: 'reading', meaning: 'meaning');
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(store: store, words: [word]),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pumpAndSettle();

    for (var trip = 0; trip < 4; trip++) {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
    await tester.pumpAndSettle();

    expect(find.text('resume'), findsOneWidget);
    expect(find.text('meaning'), findsOneWidget);
    expect(
        calls.any((call) =>
            call.method == 'capture' && call.arguments['target'] == 'study'),
        isTrue);
  });

  testWidgets('cached study keeps the revealed card when remote progress moves',
      (tester) async {
    SharedPreferences.setMockInitialValues({'autoPlayPronunciation': false});
    final store = (await tester.runAsync(VocaStore.load))!;
    final book = (await tester.runAsync(() => store.addBook('cached', [
          Word(id: 101, term: 'cached card', reading: '', meaning: 'cached answer'),
          Word(id: 102, term: 'remote card', reading: '', meaning: 'remote answer'),
        ])))!;
    final active = ActiveStudy(
      queueIds: [101, 102],
      total: 2,
      memorized: 0,
      reviewed: const [],
      revealed: true,
      bookId: book.id,
      sessionIndexes: const [],
      roundTotal: 2,
    );
    final key = store.activeStudyKey(active);
    final saved =
        (await tester.runAsync(() => store.saveActiveStudyFor(key, active)))!;
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(store: store, resume: saved, preserveOpenStudy: true),
    ));
    await tester.pumpAndSettle();
    final remote = ActiveStudy.fromJson({
      ...saved.toJson(),
      'queueIds': [102],
      'roundCompleted': 1,
      'memorized': 1,
    });
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('study-card')));
      await tester.pumpAndSettle();
      expect(find.text('cached answer'), findsOneWidget);
      await store.saveActiveStudyFor(key, remote);
    });
    store.learningStateRevision.value++;
    await tester.pumpAndSettle();
    expect(find.text('cached card'), findsOneWidget);
    expect(find.text('cached answer'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('study-card-surface')),
        matching: find.text('cached card'),
      ),
      findsOneWidget,
    );
    expect(find.text('새 진도 도착 · 학습 나가기'), findsOneWidget);
    expect(store.getActiveStudyFor(key)!.queueIds, [102]);
  });

  testWidgets('study card follows the pointer beyond the old drag clamp',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final words = [
      Word(id: 9201, term: 'first', reading: '', meaning: 'one'),
      Word(id: 9202, term: 'second', reading: '', meaning: 'two'),
    ];
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(store: store, words: words),
    ));
    await tester.pumpAndSettle();

    final card = find.byKey(const ValueKey('study-card'));
    final gesture = await tester.startGesture(tester.getCenter(card));
    await gesture.moveBy(const Offset(0, -20));
    await gesture.moveBy(const Offset(0, -160));
    await gesture.moveBy(const Offset(0, -160));
    await tester.pump();

    final surface = tester
        .widget<Transform>(find.byKey(const ValueKey('study-card-surface')));
    expect(surface.transform.storage[13], lessThan(-300));
    await gesture.cancel();
    await tester.pumpAndSettle();
    final reset = tester
        .widget<Transform>(find.byKey(const ValueKey('study-card-surface')));
    expect(reset.transform.storage[12], closeTo(0, .01));
    expect(reset.transform.storage[13], closeTo(0, .01));
  });

  testWidgets('locked horizontal swipe keeps its first committed direction',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    await store.setHorizontalSwipe(true);
    final decisions = <StudyState>[];
    final words = [
      Word(id: 9251, term: 'locked', reading: '', meaning: 'one'),
      Word(id: 9252, term: 'next', reading: '', meaning: 'two'),
    ];
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(
        store: store,
        words: words,
        decisionWriter: (_, state) async => decisions.add(state),
      ),
    ));
    await tester.pumpAndSettle();

    final card = find.byKey(const ValueKey('study-card'));
    final gesture = await tester.startGesture(tester.getCenter(card));
    await gesture.moveBy(const Offset(60, 0));
    await gesture.moveBy(const Offset(60, 0));
    await gesture.moveBy(const Offset(60, 0));
    await gesture.moveBy(const Offset(60, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(-30, 0));
    await gesture.moveBy(const Offset(-30, 0));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(words.first.state, StudyState.memorized);
    expect(find.text('next'), findsOneWidget);
    await tester.pump();
    expect(decisions, [StudyState.memorized]);
  });

  testWidgets('a completed round shuffles unknown cards into the next round',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final decisions = <StudyState>[];
    final word = Word(id: 9261, term: 'final', reading: '', meaning: 'one');
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(
        store: store,
        words: [word],
        decisionWriter: (_, state) async => decisions.add(state),
      ),
    ));
    await tester.pumpAndSettle();

    final card = find.byKey(const ValueKey('study-card'));
    final gesture = await tester.startGesture(tester.getCenter(card));
    await gesture.moveBy(const Offset(0, 120));
    await gesture.moveBy(const Offset(0, 120));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(find.text('이번 학습을 모두 확인했어요'), findsOneWidget);
    expect(find.textContaining('보류 1개'), findsOneWidget);
    expect(find.text('다음 회차를 준비하고 있어요'), findsOneWidget);
    // The next round must not expose its first card before the learner closes
    // the transition dialog.
    expect(find.byKey(const ValueKey('study-card')), findsNothing);
    expect(find.text('final'), findsNothing);
    await tester.tap(find.text('보류 단어 다시 보기'));
    await tester.pumpAndSettle();
    expect(find.text('final'), findsOneWidget);
    expect(find.text('0 / 1'), findsOneWidget);
    expect(decisions, [StudyState.review]);
  });

  testWidgets('next-round dialog does not wait for queued card persistence',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final write = Completer<void>();
    final words = [
      Word(id: 9263, term: 'first', reading: '', meaning: 'one'),
      Word(id: 9264, term: 'second', reading: '', meaning: 'two'),
    ];
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(
        store: store,
        words: words,
        decisionWriter: (_, __) => write.future,
      ),
    ));
    await tester.pumpAndSettle();

    Future<void> markForReview() async {
      final card = find.byKey(const ValueKey('study-card'));
      final gesture = await tester.startGesture(tester.getCenter(card));
      await gesture.moveBy(const Offset(0, 120));
      await gesture.moveBy(const Offset(0, 120));
      await gesture.up();
      await tester.pumpAndSettle();
    }

    await markForReview();
    expect(find.text('second'), findsOneWidget);
    expect(write.isCompleted, isFalse);
    await markForReview();
    await tester.pumpAndSettle();

    expect(find.text('이번 학습을 모두 확인했어요'), findsOneWidget);
    expect(find.textContaining('보류 2개'), findsOneWidget);
    expect(find.text('다음 회차를 준비하고 있어요'), findsOneWidget);

    write.complete();
    await tester.tap(find.text('보류 단어 다시 보기'));
    await tester.pumpAndSettle();
  });

  testWidgets('a failed final-card write restores the card instead of spinning',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final word = Word(id: 9262, term: 'retry', reading: '', meaning: 'again');
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(
        store: store,
        words: [word],
        decisionWriter: (_, __) async => throw StateError('write failed'),
      ),
    ));
    await tester.pumpAndSettle();

    final card = find.byKey(const ValueKey('study-card'));
    final gesture = await tester.startGesture(tester.getCenter(card));
    await gesture.moveBy(const Offset(0, -120));
    await gesture.moveBy(const Offset(0, -120));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 400));
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('retry'), findsOneWidget);
    expect(find.text('0 / 1'), findsOneWidget);
    expect(
      find.text('마지막 카드 저장에 실패해 카드를 되돌렸어요. 다시 선택해 주세요.'),
      findsOneWidget,
    );
    expect(word.state, StudyState.fresh);
  });

  testWidgets('the waiting card stays fixed while it becomes the front card',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final words = [
      Word(id: 9301, term: 'front', reading: '', meaning: 'one'),
      Word(id: 9302, term: 'waiting', reading: '', meaning: 'two'),
      Word(id: 9303, term: 'third', reading: '', meaning: 'three'),
    ];
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(store: store, words: words),
    ));
    await tester.pumpAndSettle();

    final waiting = find.byKey(const ValueKey('next-study-card'));
    final waitingRect = tester.getRect(waiting);
    final card = find.byKey(const ValueKey('study-card'));
    final gesture = await tester.startGesture(tester.getCenter(card));
    await gesture.moveBy(const Offset(0, -80));
    await gesture.moveBy(const Offset(0, -80));
    await gesture.moveBy(const Offset(0, -80));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 120));
    expect(tester.getRect(waiting), waitingRect);

    await tester.pumpAndSettle();
    expect(find.text('waiting'), findsOneWidget);
    final promoted = tester
        .widget<Transform>(find.byKey(const ValueKey('study-card-surface')));
    expect(tester.getRect(find.byKey(const ValueKey('study-card-surface'))),
        waitingRect);
    expect(promoted.transform.storage[12], closeTo(0, .01));
    expect(promoted.transform.storage[13], closeTo(0, .01));
  });

  testWidgets('the next card does not wait for decision persistence',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final write = Completer<void>();
    final words = [
      Word(id: 9401, term: 'front', reading: '', meaning: 'one'),
      Word(id: 9402, term: 'next', reading: '', meaning: 'two'),
      Word(id: 9403, term: 'third', reading: '', meaning: 'three'),
    ];
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(
        store: store,
        words: words,
        decisionWriter: (_, __) => write.future,
      ),
    ));
    await tester.pumpAndSettle();

    final card = find.byKey(const ValueKey('study-card'));
    final gesture = await tester.startGesture(tester.getCenter(card));
    await gesture.moveBy(const Offset(0, -80));
    await gesture.moveBy(const Offset(0, -80));
    await gesture.moveBy(const Offset(0, -80));
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    final surface = find.byKey(const ValueKey('study-card-surface'));
    expect(find.descendant(of: surface, matching: find.text('next')),
        findsOneWidget);
    expect(write.isCompleted, isFalse);

    write.complete();
    await tester.pumpAndSettle();
  });

  testWidgets('leaving study does not wait for pending decision persistence',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final write = Completer<void>();
    final words = [
      Word(id: 9451, term: 'front', reading: '', meaning: 'one'),
      Word(id: 9452, term: 'next', reading: '', meaning: 'two'),
    ];
    await tester.pumpWidget(MaterialApp(
      home: const Scaffold(body: Center(child: Text('home'))),
    ));
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(navigator.push(MaterialPageRoute<void>(
      builder: (_) => CardStudyPage(
        store: store,
        words: words,
        decisionWriter: (_, __) => write.future,
      ),
    )));
    await tester.pumpAndSettle();

    final card = find.byKey(const ValueKey('study-card'));
    final gesture = await tester.startGesture(tester.getCenter(card));
    await gesture.moveBy(const Offset(0, -240));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 400));
    expect(write.isCompleted, isFalse);

    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pump();
    await tester.pump();
    expect(find.text('home'), findsOneWidget);
    expect(write.isCompleted, isFalse);

    write.complete();
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pumpAndSettle();
    expect((await VocaStore.load()).activeStudies, isNotEmpty);
  });

  testWidgets('starts multiple selected sessions from the study tab',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final defaultBook = store.books.first..isFavorite = true;
    await store.updateBook(defaultBook);
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    final controls = find.byKey(const ValueKey('home-study-controls'));
    final favoritesList = find.byKey(const ValueKey('favorite-books-list'));
    final normalControlsHeight = tester.getSize(controls).height;
    final normalListTop = tester.getTopLeft(favoritesList).dy;
    await tester.tap(find.byKey(const ValueKey('multi-session-study')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 160));
    final middleControlsHeight = tester.getSize(controls).height;
    expect(middleControlsHeight, lessThan(normalControlsHeight));
    await tester.pumpAndSettle();
    expect(
        tester.getSize(controls).height, lessThan(normalControlsHeight - 70));
    expect(tester.getTopLeft(favoritesList).dy, lessThan(normalListTop - 70));
    expect(find.byType(BottomSheet), findsNothing);
    final firstSession =
        find.byKey(const ValueKey('favorite-session-checkbox-default-0'));
    final secondSession =
        find.byKey(const ValueKey('favorite-session-checkbox-default-1'));
    expect(firstSession, findsNothing);
    expect(secondSession, findsNothing);
    await tester.tap(find.byKey(const ValueKey('favorite-sessions-default')));
    await tester.pumpAndSettle();
    expect(firstSession, findsOneWidget);
    expect(secondSession, findsOneWidget);

    await tester.tap(firstSession);
    await tester.pumpAndSettle();
    await tester.ensureVisible(secondSession);
    await tester.pumpAndSettle();
    await tester.tap(secondSession);
    await tester.pumpAndSettle();
    expect(find.textContaining('2개 세션'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('start-multi-session-study')));
    await tester.pumpAndSettle();

    expect(find.textContaining('0 /'), findsOneWidget);
    // The compact study header identifies the card currently on screen, not
    // the entire combined queue.
    expect(find.byKey(const ValueKey('study-session-context')), findsOneWidget);
    expect(find.text('단어 1~10'), findsOneWidget);
  });

  testWidgets('leaving an active study saves progress immediately',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('home-action-study')));
    await tester.pumpAndSettle();

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('학습을 잠시 중지할까요?'), findsOneWidget);
    expect(find.byKey(const ValueKey('study-card')), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('학습을 잠시 중지할까요?'), findsNothing);
    expect(find.byKey(const ValueKey('study-card')), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('메인으로'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('study-card')), findsNothing);
    expect((await VocaStore.load()).activeStudy, isNotNull);

    await tester.tap(find.byKey(const ValueKey('home-action-study')));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    expect(find.text('학습을 잠시 중지할까요?'), findsNothing);
    expect(find.byKey(const ValueKey('study-card')), findsNothing);
    expect((await VocaStore.load()).activeStudy, isNotNull);
  });

  testWidgets('active home study can choose another No. course from favorites',
      (WidgetTester tester) async {
    final book = WordBook(
      id: 'course-picker-book',
      name: 'Course picker',
      isFavorite: true,
      words: List.generate(
        100,
        (index) => Word(
          id: 50000 + index,
          term: 'word-$index',
          reading: '',
          meaning: 'meaning-$index',
        ),
      ),
    );
    SharedPreferences.setMockInitialValues({
      'books': jsonEncode([book.toJson()]),
      'quickBook': book.id,
      'rangeCourseMigrationV3': true,
    });
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('home-action-study')));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('학습을 잠시 중지할까요?'), findsOneWidget);
    await tester.tap(find.text('메인으로'));
    await tester.pumpAndSettle();

    expect(
        find.byKey(const ValueKey('home-change-study-course')), findsNothing);
    await tester.tap(find.byKey(ValueKey('favorite-sessions-${book.id}')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(ValueKey('favorite-${book.id}-course-0-100')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey('favorite-${book.id}-course-0-100')),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('study-card')), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('학습을 잠시 중지할까요?'), findsOneWidget);
    await tester.tap(find.text('메인으로'));
    await tester.pumpAndSettle();
    expect(
        (await VocaStore.load()).activeCourseForBook(book.id)?.rangeEnd, 100);
  });

  testWidgets('selects sessions across multiple favorite word books',
      (WidgetTester tester) async {
    final first = WordBook(
      id: 'favorite-a',
      name: 'Favorite A',
      isFavorite: true,
      words: [Word(id: 9001, term: 'alpha', reading: '', meaning: 'A')],
    );
    final second = WordBook(
      id: 'favorite-b',
      name: 'Favorite B',
      isFavorite: true,
      words: [Word(id: 9002, term: 'beta', reading: '', meaning: 'B')],
    );
    SharedPreferences.setMockInitialValues({
      'books': jsonEncode([first.toJson(), second.toJson()]),
      'quickBook': first.id,
    });

    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('multi-session-study')));
    await tester.pumpAndSettle();

    final firstSession =
        find.byKey(ValueKey('favorite-session-checkbox-${first.id}-0'));
    final secondSession =
        find.byKey(ValueKey('favorite-session-checkbox-${second.id}-0'));
    expect(firstSession, findsNothing);
    expect(secondSession, findsNothing);
    await tester.tap(find.byKey(ValueKey('favorite-sessions-${first.id}')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(firstSession);
    await tester.pumpAndSettle();
    await tester.tap(firstSession);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('favorite-sessions-${second.id}')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(secondSession);
    await tester.pumpAndSettle();
    await tester.tap(secondSession);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('start-multi-session-study')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('study-card')), findsOneWidget);
    final active = (await VocaStore.load()).activeStudy!;
    expect(active.sessionSelections.keys, containsAll([first.id, second.id]));
    expect(active.queueBookIds, hasLength(2));
  });

  testWidgets('completes every selected session across word books',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    await store.addBook('A', [
      Word(id: 9101, term: 'alpha', reading: '', meaning: 'A'),
    ]);
    await store.addBook('B', [
      Word(id: 9102, term: 'beta', reading: '', meaning: 'B'),
    ]);
    final first = store.books[store.books.length - 2];
    final second = store.books.last;
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(
        store: store,
        words: [first.words.single, second.words.single],
        sessionSelections: {
          first.id: const [0],
          second.id: const [0],
        },
      ),
    ));
    await tester.pumpAndSettle();

    for (var index = 0; index < 2; index++) {
      await tester.drag(
          find.byKey(const ValueKey('study-card')), const Offset(0, -240));
      await tester.pumpAndSettle();
    }

    expect(store.isSessionCompleted(first.id, 0), isTrue);
    expect(store.isSessionCompleted(second.id, 0), isTrue);
  });

  testWidgets('card ink effects are clipped to the rounded card shape',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    final context = tester.element(find.byType(Card).first);
    expect(Theme.of(context).cardTheme.clipBehavior, Clip.antiAlias);
  });

  testWidgets('favorite book appears on the study tab',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final firstCourseEnd =
        min(50, (await VocaStore.load()).books.first.words.length);
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    await tester.tap(find.text('단어장'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('favorite-default')));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.star), findsOneWidget);

    await tester.tap(find.text('학습'));
    await tester.pumpAndSettle();

    expect(find.text('즐겨찾기 단어장'), findsOneWidget);
    expect(find.textContaining('즐겨찾기한 단어장이 없습니다.'), findsNothing);
    expect(find.text('기본 단어장'), findsWidgets);

    final favoriteHeader = find.ancestor(
      of: find.byKey(const ValueKey('favorite-sessions-default')),
      matching: find.byType(ListTile),
    );
    await tester.tap(favoriteHeader);
    await tester.pumpAndSettle();
    expect(
      find.byKey(ValueKey('favorite-default-course-0-$firstCourseEnd')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('favorite-default-session-0')),
      findsNothing,
    );
  });

  testWidgets('favorite list scroll collapses and restores the home header',
      (WidgetTester tester) async {
    final books = List.generate(9, (bookIndex) {
      return WordBook(
        id: 'favorite-$bookIndex',
        name: 'Favorite $bookIndex',
        isFavorite: true,
        words: List.generate(
          20,
          (wordIndex) => Word(
            id: bookIndex * 100 + wordIndex,
            term: 'term-$bookIndex-$wordIndex',
            reading: '',
            meaning: 'meaning',
          ),
        ),
      );
    });
    SharedPreferences.setMockInitialValues({
      'books': jsonEncode(books.map((book) => book.toJson()).toList()),
      'quickBook': books.first.id,
    });
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    final list = find.byKey(const ValueKey('favorite-books-list'));
    final summary = find.byKey(const ValueKey('home-study-summary-morph'));
    final expandedListTop = tester.getTopLeft(list).dy;
    final expandedSummaryHeight = tester.getSize(summary).height;

    expect(summary, findsOneWidget);

    await tester.drag(list, const Offset(0, -36));
    await tester.pump();
    final middleSummaryHeight = tester.getSize(summary).height;
    expect(middleSummaryHeight, lessThan(expandedSummaryHeight));
    expect(middleSummaryHeight, greaterThan(42));

    await tester.drag(list, const Offset(0, -220));
    await tester.pump();
    final collapsedSummaryHeight = tester.getSize(summary).height;
    expect(collapsedSummaryHeight, lessThan(middleSummaryHeight));
    expect(tester.getTopLeft(list).dy, lessThan(expandedListTop));

    await tester.drag(list, const Offset(0, 420));
    await tester.pump();

    expect(tester.getSize(summary).height, closeTo(expandedSummaryHeight, 1));
  });

  testWidgets('home action segment opens wrong word study',
      (WidgetTester tester) async {
    final wrongWord = Word(
      id: 9201,
      term: 'mistake',
      reading: '',
      meaning: 'wrong answer',
      wrongCount: 2,
      lastWrongAt: DateTime(2026, 6, 28),
    );
    final book = WordBook(
      id: 'wrong-book',
      name: 'Wrong Book',
      isFavorite: true,
      words: [wrongWord],
    );
    SharedPreferences.setMockInitialValues({
      'books': jsonEncode([book.toJson()]),
      'quickBook': book.id,
    });
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('home-action-wrong')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('study-card')), findsOneWidget);
    expect(find.text('mistake'), findsOneWidget);
  });

  testWidgets('horizontal reversed swipe uses the opposite decision color',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'horizontalSwipe': true,
      'reverseSwipe': true,
    });
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('home-action-study')));
    await tester.pumpAndSettle();

    expect(find.text('<'), findsOneWidget);
    expect(find.text('>'), findsOneWidget);
    expect(find.text('알아요'), findsNothing);
    expect(find.text('모르겠어요'), findsNothing);

    final card = find.byKey(const ValueKey('study-card'));
    final gesture = await tester.startGesture(tester.getCenter(card));
    await gesture.moveBy(const Offset(80, 0));
    await gesture.moveBy(const Offset(80, 0));
    await gesture.moveBy(const Offset(80, 0));
    await tester.pump();

    final background = tester.widget<AnimatedContainer>(
        find.byKey(const ValueKey('study-card-background')));
    expect((background.decoration as BoxDecoration).color,
        const Color(0xFFFFE8E6));

    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('resilience'), findsOneWidget);
  });

  testWidgets('vertical mode accepts a right swipe as memorized',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final word = Word(term: 'right-swipe', reading: '', meaning: 'known');
    // Production study cards belong to a persisted book. The store now
    // resolves decisions by identity instead of mutating detached fixtures.
    await store.addBook('right-swipe-test', [word]);
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(store: store, words: [word]),
    ));
    await tester.pumpAndSettle();

    final card = find.byKey(const ValueKey('study-card'));
    final gesture = await tester.startGesture(tester.getCenter(card));
    await gesture.moveBy(const Offset(80, 0));
    await gesture.moveBy(const Offset(80, 0));
    await gesture.moveBy(const Offset(80, 0));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();

    expect(word.state, StudyState.memorized);
  });

  testWidgets('completed sessions use a light gray background',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'sessionSize': 5,
      'completed': ['default:0'],
    });
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('단어장'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('기본 단어장'));
    await tester.pumpAndSettle();

    final completedRow = find.ancestor(
      of: find.byKey(const ValueKey('book-default-session-0')),
      matching: find.byType(Material),
    );
    expect(tester.widget<Material>(completedRow.first).color,
        const Color(0xFFEDEDED));

    final bookCard = find.byKey(const ValueKey('book-card-default'));
    expect(tester.widget<Card>(bookCard).color, Colors.white);

    final preferences = await SharedPreferences.getInstance();
    await preferences.setStringList(
        'completed', ['default:0', 'default:1', 'default:2', 'default:3']);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    final completedBookCard = find.byKey(const ValueKey('book-card-default'));
    expect(
        tester.widget<Card>(completedBookCard).color, const Color(0xFFEDEDED));
  });

  testWidgets('kanji controls preserve exact term centering',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final word = Word(term: '漢字', reading: 'かんじ', meaning: '한자');
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(store: store, words: [word]),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('copy-han-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('copy-han-1')), findsOneWidget);
    expect(find.byIcon(Icons.copy_outlined), findsOneWidget);
    final termCenter =
        tester.getCenter(find.byKey(const ValueKey('tappable-study-term')));
    expect(tester.getCenter(find.byKey(const ValueKey('copy-han-0'))).dy,
        closeTo(termCenter.dy, 1));
    expect(tester.getCenter(find.byKey(const ValueKey('copy-han-1'))).dy,
        closeTo(termCenter.dy, 1));
    final cardCenter =
        tester.getCenter(find.byKey(const ValueKey('study-card-surface')));
    expect((termCenter.dx - cardCenter.dx).abs(), lessThan(1));
    expect(tester.getCenter(find.byKey(const ValueKey('copy-word'))).dx,
        greaterThan(termCenter.dx));
  });

  testWidgets('kanji tap opens lookup and double tap or long press copies',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    await store.setChatGptConversationUrl('https://chatgpt.com/c/study-kanji');
    final service = KanjiLookupService(
      koreanDataLoader: () async => '{"遺":"남길 유"}',
      japaneseFetcher: (_) async => {
        'kanji': '遺',
        'meanings': ['leave behind'],
        'on_readings': ['イ'],
        'kun_readings': <String>[],
      },
    );
    final externalCalls = <MethodCall>[];
    final copiedTexts = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(externalLinkChannel, (call) async {
      externalCalls.add(call);
      return true;
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copiedTexts.add((call.arguments as Map)['text'] as String);
      }
      if (call.method == 'Clipboard.getData') {
        return <String, dynamic>{'text': '遺'};
      }
      return null;
    });
    addTearDown(
        () => messenger.setMockMethodCallHandler(externalLinkChannel, null));
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final word = Word(
      term: '遺跡',
      reading: 'いせき',
      meaning: '유적',
    );
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(
        store: store,
        words: [word],
        kanjiLookupService: service,
      ),
    ));
    await tester.pumpAndSettle();

    final firstKanji = find.byKey(const ValueKey('copy-han-0'));
    await tester.tap(firstKanji);
    await tester.pumpAndSettle();
    expect(
        find.byKey(const ValueKey('kanji-detail-character')), findsOneWidget);
    expect(find.text('남길 유'), findsOneWidget);
    expect(find.textContaining('음독: イ'), findsOneWidget);
    expect(find.textContaining('영문 뜻: leave behind'), findsOneWidget);
    final detailCharacter =
        find.byKey(const ValueKey('kanji-detail-character'));
    final detailCopy = find.byKey(const ValueKey('copy-kanji-detail'));
    expect(tester.getCenter(detailCopy).dx,
        greaterThan(tester.getCenter(detailCharacter).dx));
    expect(tester.getCenter(detailCopy).dy,
        closeTo(tester.getCenter(detailCharacter).dy, 1));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('kanji-detail-character')), findsNothing);
    expect(find.text('학습을 잠시 중지할까요?'), findsNothing);
    expect(find.byKey(const ValueKey('study-card')), findsOneWidget);

    await tester.tap(firstKanji);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('open-naver-hanja')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(externalCalls.single.arguments, {
      'url': 'https://hanja.dict.naver.com/#/search?query=%E9%81%BA',
    });

    await tester
        .ensureVisible(find.byKey(const ValueKey('open-chatgpt-kanji')));
    final wordQuestionCenter =
        tester.getCenter(find.byKey(const ValueKey('open-chatgpt-word')));
    final meaningQuestionCenter = tester
        .getCenter(find.byKey(const ValueKey('open-chatgpt-meaning-origin')));
    final examplesQuestionCenter =
        tester.getCenter(find.byKey(const ValueKey('open-chatgpt-examples')));
    final kanjiQuestionCenter =
        tester.getCenter(find.byKey(const ValueKey('open-chatgpt-kanji')));
    expect(wordQuestionCenter.dx, lessThan(meaningQuestionCenter.dx));
    expect(wordQuestionCenter.dy, closeTo(meaningQuestionCenter.dy, 1));
    expect(examplesQuestionCenter.dx, lessThan(kanjiQuestionCenter.dx));
    expect(examplesQuestionCenter.dy, closeTo(kanjiQuestionCenter.dy, 1));
    expect(wordQuestionCenter.dy, lessThan(examplesQuestionCenter.dy));
    final callsBeforeKanjiQuestion = externalCalls.length;
    await tester.tap(find.byKey(const ValueKey('open-chatgpt-kanji')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(externalCalls, hasLength(callsBeforeKanjiQuestion + 1));
    expect(externalCalls.last.method, 'openUrl');
    final chatGptUrl =
        Uri.parse((externalCalls.last.arguments as Map)['url'] as String);
    expect(chatGptUrl.scheme, 'https');
    expect(chatGptUrl.host, 'chatgpt.com');
    expect(chatGptUrl.path, '/c/study-kanji');
    expect(chatGptUrl.queryParameters['q'], contains('遺跡'));
    await tester.ensureVisible(find.byKey(const ValueKey('open-chatgpt-word')));
    await tester.tap(find.byKey(const ValueKey('open-chatgpt-word')));
    await tester.pump(const Duration(milliseconds: 100));
    final wordChatGptUrl =
        Uri.parse((externalCalls.last.arguments as Map)['url'] as String);
    expect(wordChatGptUrl.path, '/c/study-kanji');
    expect(wordChatGptUrl.queryParameters['q'], contains('핵심 뉘앙스'));

    await tester.ensureVisible(
        find.byKey(const ValueKey('open-chatgpt-meaning-origin')));
    await tester.tap(find.byKey(const ValueKey('open-chatgpt-meaning-origin')));
    await tester.pump(const Duration(milliseconds: 100));
    final meaningOriginUrl =
        Uri.parse((externalCalls.last.arguments as Map)['url'] as String);
    expect(meaningOriginUrl.queryParameters['q'], contains('왜 이런 뜻'));
    expect(meaningOriginUrl.queryParameters['q'], contains('억지 한자 풀이'));

    Navigator.of(tester
            .element(find.byKey(const ValueKey('kanji-detail-character'))))
        .pop();
    await tester.pumpAndSettle();
    ScaffoldMessenger.of(tester.element(firstKanji)).clearSnackBars();
    await tester.pumpAndSettle();

    await tester.tap(firstKanji);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(firstKanji);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.idle();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(copiedTexts.last, '遺');
    expect(find.text('“遺” 복사 완료'), findsOneWidget);

    await tester.longPress(firstKanji);
    await tester.pump(const Duration(milliseconds: 100));
    expect(copiedTexts.sublist(copiedTexts.length - 2), ['遺', '遺']);
  });

  testWidgets('kana-only term opens the same word detail sheet',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final word = Word(
      term: 'いやらしい',
      reading: 'いやらしい',
      meaning: '불쾌하다',
    );
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(store: store, words: [word]),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('open-kana-word-detail')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('kana-word-detail-term')), findsOneWidget);
    expect(find.text('いやらしい'), findsWidgets);
    expect(find.text('불쾌하다'), findsOneWidget);
    expect(find.byKey(const ValueKey('open-chatgpt-word')), findsOneWidget);
    expect(find.byKey(const ValueKey('open-chatgpt-meaning-origin')),
        findsOneWidget);
    expect(find.byKey(const ValueKey('open-chatgpt-kanji')), findsNothing);
    expect(find.byKey(const ValueKey('open-chatgpt-kanji-placeholder')),
        findsOneWidget);
    final wordQuestionCenter =
        tester.getCenter(find.byKey(const ValueKey('open-chatgpt-word')));
    final meaningQuestionCenter = tester
        .getCenter(find.byKey(const ValueKey('open-chatgpt-meaning-origin')));
    final examplesQuestionCenter =
        tester.getCenter(find.byKey(const ValueKey('open-chatgpt-examples')));
    final placeholderCenter = tester.getCenter(
        find.byKey(const ValueKey('open-chatgpt-kanji-placeholder')));
    expect(wordQuestionCenter.dx, lessThan(meaningQuestionCenter.dx));
    expect(wordQuestionCenter.dy, closeTo(meaningQuestionCenter.dy, 1));
    expect(examplesQuestionCenter.dx, lessThan(placeholderCenter.dx));
    expect(examplesQuestionCenter.dy, closeTo(placeholderCenter.dy, 1));
    expect(wordQuestionCenter.dy, lessThan(examplesQuestionCenter.dy));
    expect(find.byKey(const ValueKey('open-naver-hanja')), findsNothing);
  });

  testWidgets('study header keeps auto pronunciation in a compact toggle',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final speechCalls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    const pathProviderChannel =
        MethodChannel('plugins.flutter.io/path_provider');
    messenger.setMockMethodCallHandler(pathProviderChannel, (call) async {
      if (call.method == 'getApplicationSupportDirectory') {
        return Directory.systemTemp.path;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(studySpeechChannel, (call) async {
      speechCalls.add(call);
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(pathProviderChannel, null);
      messenger.setMockMethodCallHandler(studySpeechChannel, null);
    });
    final store = await VocaStore.load();
    expect(store.autoPlayPronunciation, isTrue);
    final word = Word(
      term: '発音',
      reading: 'はつおん',
      meaning: '발음',
    );
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(store: store, words: [word]),
    ));
    await tester.pumpAndSettle();

    final toggle = find.byKey(const ValueKey('auto-pronunciation-toggle'));
    expect(toggle, findsOneWidget);
    expect(find.text('발음 자동 재생'), findsNothing);
    expect(
        find.descendant(
            of: toggle, matching: find.byIcon(Icons.volume_up_outlined)),
        findsOneWidget);

    await tester.tap(toggle);
    await tester.pump();
    expect(store.autoPlayPronunciation, isFalse);
    expect(find.text('자동 발음을 껐어요'), findsOneWidget);
    expect(
        find.descendant(
            of: toggle, matching: find.byIcon(Icons.volume_off_outlined)),
        findsOneWidget);
    await tester.pumpAndSettle();
    expect((await VocaStore.load()).autoPlayPronunciation, isFalse);
    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pumpAndSettle();
    expect(speechCalls, isEmpty);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect((await VocaStore.load()).autoPlayPronunciation, isTrue);
    expect(speechCalls, isEmpty);
    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pump();
    final ttsCalls = speechCalls.where((call) => call.method == 'speak');
    expect(ttsCalls, hasLength(1));
    expect(ttsCalls.single.arguments['text'], 'はつおん');
  });

  testWidgets('compact pronunciation toolbar fits a narrow study screen',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(
        store: store,
        words: [Word(term: '発音', reading: 'はつおん', meaning: '발음')],
      ),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final toggle = find.byKey(const ValueKey('auto-pronunciation-toggle'));
    expect(toggle.hitTestable(), findsOneWidget);
    expect(
        tester.getBottomRight(toggle).dy,
        lessThan(
            tester.getTopLeft(find.byKey(const ValueKey('study-card'))).dy));
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(store.autoPlayPronunciation, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('study card fades details in term-reading-meaning order',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final speechCalls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(studySpeechChannel, (call) async {
      speechCalls.add(call);
      return null;
    });
    addTearDown(
        () => messenger.setMockMethodCallHandler(studySpeechChannel, null));
    final store = await VocaStore.load();
    final word = Word(
      term: 'target-word',
      reading: 'いせき',
      meaning: '유적',
      example: 'example sentence',
      exampleMeaning: '예문 뜻',
    );
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(store: store, words: [word]),
    ));
    await tester.pumpAndSettle();

    expect(find.text('target-word'), findsOneWidget);
    expect(find.text('いせき'), findsNothing);
    expect(find.text('유적'), findsNothing);
    final termRichText = tester.widget<Text>(
      find.byKey(const ValueKey('tappable-study-term')),
    );
    expect(termRichText.maxLines, 2);
    expect(termRichText.softWrap, isTrue);
    expect(termRichText.overflow, TextOverflow.ellipsis);

    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pumpAndSettle();
    final ttsCalls = speechCalls.where((call) => call.method == 'speak');
    expect(ttsCalls, hasLength(1));
    expect(ttsCalls.single.method, 'speak');
    expect(ttsCalls.single.arguments, {
      'text': 'いせき',
      'language': 'ja-JP',
    });
    expect(find.text('いせき'), findsOneWidget);
    expect(find.text('유적'), findsOneWidget);
    expect(find.byType(TweenAnimationBuilder<double>), findsNothing);

    final positions = [
      'target-word',
      'いせき',
      '유적',
      'example sentence',
      '예문 뜻',
    ].map((text) => tester.getCenter(find.text(text)).dy).toList();
    expect(positions, orderedEquals([...positions]..sort()));

    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pumpAndSettle();
    expect(speechCalls, hasLength(1));
  });

  testWidgets('study card can put reading above and hide examples',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'readingAboveTerm': true,
      'showExamples': false,
    });
    final store = await VocaStore.load();
    final word = Word(
      term: '遺跡',
      reading: 'いせき',
      meaning: '유적',
      example: 'example sentence',
      exampleMeaning: '예문 뜻',
    );
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(store: store, words: [word]),
    ));
    await tester.pumpAndSettle();
    final termBefore =
        tester.getCenter(find.byKey(const ValueKey('tappable-study-term'))).dy;
    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pumpAndSettle();

    expect(
        tester.getCenter(find.text('いせき')).dy,
        lessThan(tester
            .getCenter(find.byKey(const ValueKey('tappable-study-term')))
            .dy));
    expect(
      tester.getCenter(find.byKey(const ValueKey('tappable-study-term'))).dy,
      closeTo(termBefore, 1),
    );
    expect(find.text('example sentence'), findsNothing);
    expect(find.text('예문 뜻'), findsNothing);
  });

  testWidgets('flip saves face locally before running full sync after rotation',
      (tester) async {
    SharedPreferences.setMockInitialValues({'flipCard': true});
    final store = await VocaStore.load();
    final word = Word(term: 'target', reading: 'reading', meaning: 'meaning');
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(store: store, words: [word]),
    ));
    await tester.pumpAndSettle();
    var fullSyncCount = 0;
    store.cloudChanges.beforeLearningStateChange = () async {
      fullSyncCount++;
    };
    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(store.activeStudies.values.single.revealed, isTrue);
    expect(fullSyncCount, 0);
    await tester.pumpAndSettle();
    expect(fullSyncCount, 1);
    expect(word.correctCount, 0);
    expect(word.wrongCount, 0);
    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(store.activeStudies.values.single.revealed, isFalse);
    expect(fullSyncCount, 1);
    await tester.pumpAndSettle();
    expect(fullSyncCount, 2);
  });

  testWidgets('flipped card keeps drag movement in screen direction',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({'flipCard': true});
    final store = await VocaStore.load();
    final word =
        Word(term: 'target-word', reading: 'reading', meaning: 'meaning');
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(store: store, words: [word]),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pumpAndSettle();

    final surface = find.byKey(const ValueKey('study-card-surface'));
    final gesture = await tester.startGesture(tester.getCenter(surface));
    await gesture.moveBy(const Offset(25, 0));
    await gesture.moveBy(const Offset(25, 0));
    await tester.pump();
    final moved = tester.widget<Transform>(surface);
    expect(moved.transform.storage[12], greaterThan(0));
    await gesture.cancel();
  });

  testWidgets('study card font editor shows a live preview',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    final word = Word(
      term: '日本語',
      reading: 'にほんご',
      meaning: '일본어',
      example: '日本語を勉強します。',
      exampleMeaning: '일본어를 공부합니다.',
    );
    await tester.pumpWidget(MaterialApp(
      home: CardStudyPage(store: store, words: [word]),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.tune));
    await tester.pumpAndSettle();
    expect(
        find.byKey(const ValueKey('font-size-card-preview')), findsOneWidget);
    final defaultMeaning = tester
        .widget<Text>(find.byKey(const ValueKey('font-preview-meaning')))
        .style!;
    expect(defaultMeaning.fontWeight, FontWeight.w500);
    expect(defaultMeaning.color?.a, closeTo(.70, .01));
    await tester.ensureVisible(
        find.byKey(const ValueKey('preview-reading-above-setting')));
    await tester
        .tap(find.byKey(const ValueKey('preview-reading-above-setting')));
    await tester.pumpAndSettle();
    expect(
      tester.getCenter(find.byKey(const ValueKey('font-preview-reading'))).dy,
      lessThan(
          tester.getCenter(find.byKey(const ValueKey('font-preview-term'))).dy),
    );
    await tester.ensureVisible(
        find.byKey(const ValueKey('preview-show-examples-setting')));
    await tester
        .tap(find.byKey(const ValueKey('preview-show-examples-setting')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('font-preview-example')), findsNothing);
    final before = tester
        .widget<Text>(find.byKey(const ValueKey('font-preview-term')))
        .style!
        .fontSize!;

    await tester.drag(find.byType(Slider).first, const Offset(90, 0));
    await tester.pumpAndSettle();
    final after = tester
        .widget<Text>(find.byKey(const ValueKey('font-preview-term')))
        .style!
        .fontSize!;
    expect(after, greaterThan(before));

    final weightControl = find.byKey(const ValueKey('meaning-weight-slider'));
    await tester.ensureVisible(weightControl);
    final weightSlider =
        find.descendant(of: weightControl, matching: find.byType(Slider));
    await tester.drag(weightSlider, const Offset(90, 0));
    await tester.pumpAndSettle();

    final opacityControl = find.byKey(const ValueKey('meaning-opacity-slider'));
    await tester.ensureVisible(opacityControl);
    final opacitySlider =
        find.descendant(of: opacityControl, matching: find.byType(Slider));
    await tester.drag(opacitySlider, const Offset(-90, 0));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('save-card-font-sizes')));
    await tester.pumpAndSettle();
    expect(store.termFontSize, after);
    expect(store.readingAboveTerm, isTrue);
    expect(store.showExamples, isFalse);
    expect(store.meaningFontWeight, greaterThan(500));
    expect(store.meaningOpacity, lessThan(.70));
  });

  testWidgets('undo restores multiple dismissed cards in order',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('home-action-study')));
    await tester.pumpAndSettle();

    Future<void> swipeUp() async {
      final card = find.byKey(const ValueKey('study-card'));
      final gesture = await tester.startGesture(tester.getCenter(card));
      await gesture.moveBy(const Offset(0, -80));
      await gesture.moveBy(const Offset(0, -80));
      await gesture.moveBy(const Offset(0, -80));
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
    }

    await swipeUp();
    expect(find.text('resilience'), findsOneWidget);
    expect(
      tester.getCenter(find.byKey(const ValueKey('undo-study'))).dy,
      greaterThan(
        tester.getCenter(find.byKey(const ValueKey('study-card'))).dy,
      ),
    );
    await swipeUp();
    expect(find.text('ambiguous'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.undo));
    await tester.pumpAndSettle();
    expect(find.text('resilience'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.undo));
    await tester.pumpAndSettle();
    expect(find.text('ephemeral'), findsOneWidget);
  });

  testWidgets('restores the exact study card face-down after an app restart',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('home-action-study')));
    await tester.pumpAndSettle();

    final card = find.byKey(const ValueKey('study-card'));
    final gesture = await tester.startGesture(tester.getCenter(card));
    await gesture.moveBy(const Offset(0, -80));
    await gesture.moveBy(const Offset(0, -80));
    await gesture.moveBy(const Offset(0, -80));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('resilience'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('study-card')));
    await tester.pumpAndSettle();
    expect(find.text('회복력, 탄력성'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    expect(find.text('resilience'), findsOneWidget);
    expect(find.text('회복력, 탄력성'), findsNothing);
  });

  testWidgets('searches and edits a word from a word book',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    await tester.tap(find.text('단어장'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('기본 단어장'));
    await tester.pumpAndSettle();
    expect(
        find.byKey(const ValueKey('book-default-session-0')), findsOneWidget);
    await tester.tap(find.text('단어장 전체 보기'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('word-search')), 'ephem');
    await tester.pumpAndSettle();

    expect(find.text('ephemeral'), findsOneWidget);
    await tester.tap(find.text('ephemeral'));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const ValueKey('word-meaning')), '잠깐만 존재하는');
    await tester.tap(find.text('저장'));
    await tester.pumpAndSettle();

    expect(find.textContaining('잠깐만 존재하는'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('searches across every word book', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    await tester.tap(find.text('단어장'));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const ValueKey('global-word-search')), 'resilience');
    await tester.pumpAndSettle();

    expect(
        find.descendant(
            of: find.byType(ListTile), matching: find.text('resilience')),
        findsOneWidget);
    expect(find.textContaining('기본 단어장'), findsOneWidget);
  });

  testWidgets('debounces rapid search input and shows only the latest query',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('단어장'));
    await tester.pumpAndSettle();

    final field = find.byKey(const ValueKey('global-word-search'));
    await tester.enterText(field, 'ephemeral');
    await tester.enterText(field, 'resilience');
    await tester.pump(const Duration(milliseconds: 119));

    final resilienceResult = find.descendant(
      of: find.byType(ListTile),
      matching: find.text('resilience'),
    );
    expect(resilienceResult, findsNothing);
    await tester.pump(const Duration(milliseconds: 1));
    expect(resilienceResult, findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(ListTile),
        matching: find.text('ephemeral'),
      ),
      findsNothing,
    );
  });

  testWidgets('Japanese font applies to word book search results',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = await VocaStore.load();
    await store.addBook(
      '日本語',
      [Word(term: '漢字', reading: 'かんじ', meaning: '한자')],
    );
    await store.setJapaneseFont('notoSerifJP');

    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('단어장'));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const ValueKey('global-word-search')), '漢');
    await tester.pumpAndSettle();

    final result = find.text('漢字');
    expect(result, findsOneWidget);
    final theme = Theme.of(tester.element(result));
    expect(theme.textTheme.bodyMedium?.fontFamilyFallback,
        contains('NotoSerifJP'));
  });

  testWidgets('requires confirmation before deleting a word book',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    await tester.tap(find.text('단어장'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    await tester.tap(find.text('새 단어장 만들기'));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const ValueKey('text-input-dialog')), '삭제 테스트');
    await tester.tap(find.text('저장'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('편집'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    expect(find.text('단어장을 삭제할까요?'), findsOneWidget);

    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(find.text('삭제 테스트'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.text('삭제'));
    await tester.pumpAndSettle();
    expect(find.text('삭제 테스트'), findsNothing);
  });

  testWidgets('settings exposes word book Excel export selection',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('설정'));
    await tester.pumpAndSettle();

    final exportTile = find.byKey(const ValueKey('export-word-book-excel'));
    await tester.scrollUntilVisible(
      exportTile,
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(exportTile);
    await tester.pumpAndSettle();

    expect(find.text('내보낼 단어장 선택'), findsOneWidget);
    expect(
        find.byKey(const ValueKey('export-word-book-default')), findsOneWidget);
  });

  testWidgets('settings validates and saves a dedicated ChatGPT conversation',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('설정'));
    await tester.pumpAndSettle();

    final setting =
        find.byKey(const ValueKey('chatgpt-conversation-url-setting'));
    await tester.scrollUntilVisible(
      setting,
      250,
      scrollable: find.byType(Scrollable).last,
    );
    final settingTopLeft = tester.getTopLeft(setting);
    await tester.tapAt(settingTopLeft + const Offset(120, 12));
    await tester.pumpAndSettle();

    final input = find.byKey(const ValueKey('chatgpt-conversation-url-input'));
    await tester.enterText(input, 'https://example.com/c/wrong');
    await tester
        .tap(find.byKey(const ValueKey('save-chatgpt-conversation-url')));
    await tester.pumpAndSettle();
    expect(find.textContaining('chatgpt.com/c/'), findsWidgets);

    await tester.enterText(input,
        'https://chatgpt.com/g/g-p-japanese-study/c/hanja-study?temporary=true#bottom');
    await tester
        .tap(find.byKey(const ValueKey('save-chatgpt-conversation-url')));
    await tester.pumpAndSettle();

    final reloaded = await VocaStore.load();
    expect(reloaded.chatGptConversationUrl,
        'https://chatgpt.com/g/g-p-japanese-study/c/hanja-study');
  });

  testWidgets('Japanese font dropdown fits a narrow settings screen',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({'japaneseFont': 'notoSerifJP'});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('설정'));
    await tester.pumpAndSettle();

    final dropdown = find.byKey(const ValueKey('japanese-font-setting'));
    await tester.scrollUntilVisible(
      dropdown,
      250,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();

    expect(find.text('일본어 명조체'), findsNothing);
    expect(find.text('Noto Serif JP'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('word book reorder defines a rounded drag proxy',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('단어장'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('편집'));
    await tester.pumpAndSettle();

    final reorderable = tester.widget<ReorderableListView>(
      find.byType(ReorderableListView),
    );
    expect(reorderable.proxyDecorator, isNotNull);
  });

  test('range completion is independent of global word history', () async {
    final book = WordBook(
      id: 'range-completion-book',
      name: 'Range completion',
      words: List.generate(
        100,
        (index) => Word(
          id: 20000 + index,
          term: 'word-$index',
          reading: '',
          meaning: 'meaning-$index',
          state: index < 68 ? StudyState.memorized : StudyState.review,
        ),
      ),
    );
    SharedPreferences.setMockInitialValues({
      'books': jsonEncode([book.toJson()]),
      'quickBook': book.id,
      'rangeCourseMigrationV4': true,
    });
    final store = await VocaStore.load();

    expect(await store.completeRangeCourse(book.id, 0, 100), isTrue);
    expect(store.coursePassesFor(book.id, 0, 100), 1);

    // Global word states do not determine any overlapping range course.
    expect(await store.completeRangeCourse(book.id, 0, 50), isTrue);
    expect(store.coursePassesFor(book.id, 0, 50), 1);
    expect(store.coursePassesFor(book.id, 0, 100), 1);

    for (final word in store.books.single.words) {
      word.state = StudyState.memorized;
    }
    await store.updateBook(store.books.single);

    expect(await store.completeRangeCourse(book.id, 0, 100), isTrue);
    expect(store.coursePassesFor(book.id, 0, 100), 2);
  });

  test('reopening a range resets only that range progress', () async {
    final book = WordBook(
      id: 'range-repair-book',
      name: 'Range repair',
      words: List.generate(
        100,
        (index) => Word(
          id: 21000 + index,
          term: 'word-$index',
          reading: '',
          meaning: 'meaning-$index',
          state: index < 68 ? StudyState.memorized : StudyState.review,
          wrongCount: index == 99 ? 7 : 0,
        ),
      ),
    );
    SharedPreferences.setMockInitialValues({
      'books': jsonEncode([book.toJson()]),
      'quickBook': book.id,
      'rangeCourseMigrationV3': true,
      'rangeCoursePassesV2': jsonEncode({'${book.id}:0:100': 1}),
    });
    final store = await VocaStore.load();

    final repaired = await store.reopenIncompleteRangeCourse(book.id, 0, 100);

    expect(repaired, isNotNull);
    expect(repaired!.total, 100);
    expect(repaired.memorized, 0);
    expect(repaired.queueIds, hasLength(100));
    expect(store.coursePassesFor(book.id, 0, 100), 0);
    expect(store.activeCourseForBook(book.id)?.rangeEnd, 100);
    expect(store.books.single.words.last.wrongCount, 7);
  });

  testWidgets('completed range shows historical 100/100 even if states change',
      (WidgetTester tester) async {
    final book = WordBook(
      id: 'completed-range-display',
      name: 'Completed range',
      isFavorite: true,
      words: List.generate(
        100,
        (index) => Word(
          id: 51000 + index,
          term: 'word-$index',
          reading: '',
          meaning: 'meaning-$index',
          state: index < 68 ? StudyState.memorized : StudyState.review,
        ),
      ),
    );
    SharedPreferences.setMockInitialValues({
      'books': jsonEncode([book.toJson()]),
      'quickBook': book.id,
      'rangeCourseMigrationV3': true,
      'rangeCoursePassesV2': jsonEncode({'${book.id}:0:100': 1}),
    });

    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('favorite-sessions-${book.id}')));
    await tester.pumpAndSettle();

    expect(find.textContaining('누적 암기 100/100 · 1회독 완료'), findsOneWidget);
    expect(find.textContaining('남은 32개 이어서'), findsNothing);
  });

  testWidgets('overlapping bundle sessions keep independent progress',
      (WidgetTester tester) async {
    final book = WordBook(
      id: 'independent-bundle-progress',
      name: 'Independent bundles',
      isFavorite: true,
      words: List.generate(
        100,
        (index) => Word(
          id: 52000 + index,
          term: 'word-$index',
          reading: '',
          meaning: 'meaning-$index',
          state: index < 50 ? StudyState.memorized : StudyState.fresh,
        ),
      ),
    );
    SharedPreferences.setMockInitialValues({
      'books': jsonEncode([book.toJson()]),
      'quickBook': book.id,
      'rangeCourseMigrationV3': true,
      'rangeCoursePassesV2': jsonEncode({'${book.id}:0:50': 1}),
    });

    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('favorite-sessions-${book.id}')));
    await tester.pumpAndSettle();

    expect(
      find.textContaining('누적 암기 50/50 · 1회독 완료'),
      findsOneWidget,
    );
    expect(find.textContaining('누적 암기 0/100'), findsOneWidget);
    expect(find.textContaining('누적 암기 50/100'), findsNothing);
  });

  testWidgets('home starts the suggested cumulative range directly',
      (WidgetTester tester) async {
    final book = WordBook(
      id: 'home-range-book',
      name: 'Home range',
      words: List.generate(
        103,
        (index) => Word(
          id: 22000 + index,
          term: 'word-$index',
          reading: '',
          meaning: 'meaning-$index',
        ),
      ),
    );
    SharedPreferences.setMockInitialValues({
      'books': jsonEncode([book.toJson()]),
      'quickBook': book.id,
      'rangeCourseMigrationV3': true,
    });

    await tester.pumpWidget(const VocaFlowApp());
    await tester.pumpAndSettle();

    expect(find.text('No.0~50'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('home-action-study')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('study-card')), findsOneWidget);
    final store = await VocaStore.load();
    expect(store.activeCourseForBook(book.id)?.rangeStart, 0);
    expect(store.activeCourseForBook(book.id)?.rangeEnd, 50);
  });
}
