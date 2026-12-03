import 'models.dart';

/// These APIs are used only by the web downloader and local book loader.
/// Native clients use Dart isolates directly.
Future<Map<String, dynamic>> decodeVerifiedLearningPayloadInWorker({
  required List<Map<String, dynamic>> chunks,
  required int expectedCount,
  required int expectedLength,
  required String revision,
}) async =>
    throw UnsupportedError('Browser workers are unavailable.');

Future<List<WordBook>> decodeBookListInWorker(String encodedBooks) async =>
    throw UnsupportedError('Browser workers are unavailable.');
