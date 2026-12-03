/// This API is only used by the web downloader. Native clients use a Dart
/// isolate directly, and non-web unit environments retain the old path.
Future<Map<String, dynamic>> decodeVerifiedLearningPayloadInWorker({
  required List<Map<String, dynamic>> chunks,
  required int expectedCount,
  required int expectedLength,
  required String revision,
}) async =>
    throw UnsupportedError('Browser workers are unavailable.');
