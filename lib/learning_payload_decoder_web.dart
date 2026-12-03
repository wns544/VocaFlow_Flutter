// ignore_for_file: deprecated_member_use, avoid_web_libraries_in_flutter
import 'dart:async';
import 'dart:html' as html;
import 'dart:js_interop';

class _LearningPayloadWorker {
  html.Worker? _worker;
  StreamSubscription<html.MessageEvent>? _messages;
  StreamSubscription<html.Event>? _errors;
  int _nextRequestId = 0;
  final Map<int, Completer<Map<String, dynamic>>> _pending = {};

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

  void _handleError(html.Event event) {
    final message = event is html.ErrorEvent ? event.message : 'worker error';
    _failAll(StateError('학습 데이터 워커 오류: $message'));
  }

  void _failAll(Object error, [StackTrace? stack]) {
    for (final response in _pending.values) {
      if (!response.isCompleted) response.completeError(error, stack);
    }
    _pending.clear();
    _worker?.terminate();
    _worker = null;
    unawaited(_messages?.cancel());
    unawaited(_errors?.cancel());
    _messages = null;
    _errors = null;
  }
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
