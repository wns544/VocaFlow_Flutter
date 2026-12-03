// ignore_for_file: deprecated_member_use, avoid_web_libraries_in_flutter
import 'dart:async';
import 'dart:convert';
import 'dart:html' as html;
import 'dart:js_interop';

import 'models.dart';

class _LearningPayloadWorker {
  html.Worker? _worker;
  StreamSubscription<html.MessageEvent>? _messages;
  StreamSubscription<html.Event>? _errors;
  int _nextRequestId = 0;
  final Map<int, Completer<Map<String, dynamic>>> _pending = {};
  final Map<int, _PendingBookSegments> _pendingBooks = {};

  Future<Map<String, dynamic>> decode({
    required List<Map<String, dynamic>> chunks,
    required int expectedCount,
    required int expectedLength,
    required String revision,
  }) async {
    final worker = _ensureWorker();
    final requestId = ++_nextRequestId;
    final response = Completer<Map<String, dynamic>>();
    _pending[requestId] = response;
    try {
      worker.postMessage({
        'requestId': requestId,
        'chunks': chunks,
        'expectedCount': expectedCount,
        'expectedLength': expectedLength,
        'revision': revision,
      });
      return await response.future.timeout(
        const Duration(seconds: 90),
        onTimeout: () {
          _pending.remove(requestId);
          _failAll(TimeoutException('학습 데이터 워커 응답 시간 초과'));
          throw TimeoutException('학습 데이터 워커 응답 시간 초과');
        },
      );
    } finally {
      _pending.remove(requestId);
    }
  }

  Future<List<WordBook>> decodeBookList(String encodedBooks) async {
    final worker = _ensureWorker();
    final requestId = ++_nextRequestId;
    final pending = _PendingBookSegments();
    _pendingBooks[requestId] = pending;
    try {
      worker.postMessage({
        'requestId': requestId,
        'operation': 'splitBookSegments',
        'encodedBooks': encodedBooks,
      });
      return await pending.response.future.timeout(
        const Duration(seconds: 90),
        onTimeout: () {
          _pendingBooks.remove(requestId);
          _failAll(TimeoutException('단어장 워커 응답 시간 초과'));
          throw TimeoutException('단어장 워커 응답 시간 초과');
        },
      );
    } finally {
      _pendingBooks.remove(requestId);
    }
  }

  html.Worker _ensureWorker() {
    final current = _worker;
    if (current != null) return current;
    final worker = html.Worker(
      Uri.base.resolve('learning_payload_worker.js').toString(),
    );
    _worker = worker;
    _messages = worker.onMessage.listen(_handleMessage);
    _errors = worker.onError.listen(_handleError);
    return worker;
  }

  void _handleMessage(html.MessageEvent event) {
    try {
      final raw = (event.data as JSAny).dartify();
      if (raw is! Map) throw const FormatException('잘못된 워커 응답입니다.');
      final result = Map<String, dynamic>.from(raw);
      final requestId = (result['requestId'] as num?)?.toInt();
      if (requestId != null && _pendingBooks.containsKey(requestId)) {
        _handleBookSegment(requestId, result);
        return;
      }
      final response = requestId == null ? null : _pending[requestId];
      if (response == null || response.isCompleted) return;
      if (result['ok'] != true || result['payload'] is! Map) {
        _pending.remove(requestId);
        response.completeError(
          StateError(result['error']?.toString() ?? '학습 데이터 해석 실패'),
        );
        return;
      }
      _pending.remove(requestId);
      response.complete({
        'payload': Map<String, dynamic>.from(result['payload'] as Map),
        'bytesRead': (result['bytesRead'] as num?)?.toInt() ?? 0,
        'verifyMs': (result['verifyMs'] as num?)?.toDouble() ?? 0,
        'decodeMs': (result['decodeMs'] as num?)?.toDouble() ?? 0,
      });
    } catch (error, stack) {
      _failAll(error, stack);
    }
  }

  void _handleBookSegment(int requestId, Map<String, dynamic> result) {
    final pending = _pendingBooks[requestId];
    if (pending == null || pending.response.isCompleted) return;
    switch (result['kind']) {
      case 'bookSegment':
        final index = (result['index'] as num?)?.toInt();
        final json = result['bookJson'];
        if (index != pending.books.length || json is! String) {
          pending.response.completeError(
            const FormatException('단어장 조각 순서가 잘못되었습니다.'),
          );
          _pendingBooks.remove(requestId);
          break;
        }
        final decoded = jsonDecode(json) as Map;
        pending.books
            .add(WordBook.fromJson(Map<String, dynamic>.from(decoded)));
        break;
      case 'booksComplete':
        final expectedCount = (result['count'] as num?)?.toInt();
        if (expectedCount != pending.books.length) {
          pending.response.completeError(
            const FormatException('단어장 조각이 누락되었습니다.'),
          );
        } else {
          pending.response.complete(List<WordBook>.unmodifiable(pending.books));
        }
        _pendingBooks.remove(requestId);
        break;
      case 'booksError':
        pending.response.completeError(
          StateError(result['error']?.toString() ?? '단어장 분할 실패'),
        );
        _pendingBooks.remove(requestId);
        break;
      default:
        pending.response.completeError(
          const FormatException('알 수 없는 단어장 워커 응답입니다.'),
        );
        _pendingBooks.remove(requestId);
        break;
    }
  }

  void _handleError(html.Event event) {
    final message = event is html.ErrorEvent ? event.message : 'worker error';
    _failAll(StateError('학습 데이터 워커 오류: $message'));
  }

  void _failAll(Object error, [StackTrace? stack]) {
    for (final response in _pending.values) {
      if (!response.isCompleted) response.completeError(error, stack);
    }
    _pending.clear();
    for (final pending in _pendingBooks.values) {
      if (!pending.response.isCompleted) {
        pending.response.completeError(error, stack);
      }
    }
    _pendingBooks.clear();
    _worker?.terminate();
    _worker = null;
    unawaited(_messages?.cancel());
    unawaited(_errors?.cancel());
    _messages = null;
    _errors = null;
  }
}

class _PendingBookSegments {
  final Completer<List<WordBook>> response = Completer<List<WordBook>>();
  final List<WordBook> books = [];
}

final _learningPayloadWorker = _LearningPayloadWorker();

Future<Map<String, dynamic>> decodeVerifiedLearningPayloadInWorker({
  required List<Map<String, dynamic>> chunks,
  required int expectedCount,
  required int expectedLength,
  required String revision,
}) =>
    _learningPayloadWorker.decode(
      chunks: chunks,
      expectedCount: expectedCount,
      expectedLength: expectedLength,
      revision: revision,
    );

Future<List<WordBook>> decodeBookListInWorker(String encodedBooks) =>
    _learningPayloadWorker.decodeBookList(encodedBooks);
