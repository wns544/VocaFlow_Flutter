// ignore_for_file: deprecated_member_use, avoid_web_libraries_in_flutter
import 'dart:async';
import 'dart:html' as html;
import 'dart:js_interop';

Future<Map<String, dynamic>> decodeVerifiedLearningPayloadInWorker({
  required List<Map<String, dynamic>> chunks,
  required int expectedCount,
  required int expectedLength,
  required String revision,
}) async {
  final worker = html.Worker(
    Uri.base.resolve('learning_payload_worker.js').toString(),
  );
  final response = Completer<Map<String, dynamic>>();
  late final StreamSubscription<html.MessageEvent> messages;
  late final StreamSubscription<html.Event> errors;
  messages = worker.onMessage.listen((event) {
    if (response.isCompleted) return;
    try {
      final raw = (event.data as JSAny).dartify();
      if (raw is! Map) throw const FormatException('잘못된 워커 응답입니다.');
      final result = Map<String, dynamic>.from(raw);
      if (result['ok'] != true || result['payload'] is! Map) {
        throw StateError(result['error']?.toString() ?? '학습 데이터 해석 실패');
      }
      response.complete({
        'payload': Map<String, dynamic>.from(result['payload'] as Map),
        'bytesRead': (result['bytesRead'] as num?)?.toInt() ?? 0,
        'verifyMs': (result['verifyMs'] as num?)?.toDouble() ?? 0,
        'decodeMs': (result['decodeMs'] as num?)?.toDouble() ?? 0,
      });
    } catch (error, stack) {
      response.completeError(error, stack);
    }
  });
  errors = worker.onError.listen((event) {
    if (!response.isCompleted) {
      final message = event is html.ErrorEvent ? event.message : 'worker error';
      response.completeError(StateError('학습 데이터 워커 오류: $message'));
    }
  });
  try {
    worker.postMessage({
      'chunks': chunks,
      'expectedCount': expectedCount,
      'expectedLength': expectedLength,
      'revision': revision,
    });
    return await response.future.timeout(const Duration(seconds: 90));
  } finally {
    await messages.cancel();
    await errors.cancel();
    worker.terminate();
  }
}
