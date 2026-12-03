/// Fixed-size frame timing aggregation for low-overhead runtime diagnostics.
///
/// It keeps no per-frame samples, card content, or learning progress. This is
/// used to distinguish slow Flutter builds from slow rasterization and long
/// gaps between presented frames on both native and web builds.
class FrameMetricsWindow {
  // 120 Hz sensitivity point; compare alongside 16 ms for 60 Hz displays.
  static const frameBudget120HzUs = 8333;
  static const _bucketUpperBoundsUs = <int>[
    1000,
    4000,
    8000,
    12000,
    16667,
    25000,
    33334,
    50000,
    100000,
    250000,
    1 << 30,
  ];

  final List<int> _buildBuckets = List.filled(_bucketUpperBoundsUs.length, 0);
  final List<int> _rasterBuckets = List.filled(_bucketUpperBoundsUs.length, 0);
  final List<int> _spanBuckets = List.filled(_bucketUpperBoundsUs.length, 0);
  final List<int> _gapBuckets = List.filled(_bucketUpperBoundsUs.length, 0);
  int frameCount = 0;
  int framesOver8Ms = 0;
  int framesOver16Ms = 0;
  int framesOver32Ms = 0;
  int gapsOver50Ms = 0;
  int gapsOver100Ms = 0;
  int maxBuildUs = 0;
  int maxRasterUs = 0;
  int maxSpanUs = 0;
  int maxGapUs = 0;

  bool get isEmpty => frameCount == 0 && _bucketCount(_gapBuckets) == 0;

  void addFrame({
    required int buildUs,
    required int rasterUs,
    required int spanUs,
  }) {
    frameCount++;
    _add(_buildBuckets, buildUs);
    _add(_rasterBuckets, rasterUs);
    _add(_spanBuckets, spanUs);
    if (spanUs > frameBudget120HzUs) framesOver8Ms++;
    if (spanUs > 16667) framesOver16Ms++;
    if (spanUs > 33334) framesOver32Ms++;
    if (buildUs > maxBuildUs) maxBuildUs = buildUs;
    if (rasterUs > maxRasterUs) maxRasterUs = rasterUs;
    if (spanUs > maxSpanUs) maxSpanUs = spanUs;
  }

  void addVsyncGap(int gapUs) {
    if (gapUs <= 0) return;
    _add(_gapBuckets, gapUs);
    if (gapUs > maxGapUs) maxGapUs = gapUs;
    if (gapUs > 50000) gapsOver50Ms++;
    if (gapUs > 100000) gapsOver100Ms++;
  }

  Map<String, int> summary() => {
        'frameCount': frameCount,
        'framesOver8ms': framesOver8Ms,
        'framesOver16ms': framesOver16Ms,
        'framesOver32ms': framesOver32Ms,
        'buildP95Us': _percentile(_buildBuckets, frameCount, .95),
        'buildMaxUs': maxBuildUs,
        'rasterP95Us': _percentile(_rasterBuckets, frameCount, .95),
        'rasterMaxUs': maxRasterUs,
        'frameSpanP95Us': _percentile(_spanBuckets, frameCount, .95),
        'frameSpanMaxUs': maxSpanUs,
        'frameGapCount': _bucketCount(_gapBuckets),
        'frameGapP95Us':
            _percentile(_gapBuckets, _bucketCount(_gapBuckets), .95),
        'frameGapMaxUs': maxGapUs,
        'gapsOver50ms': gapsOver50Ms,
        'gapsOver100ms': gapsOver100Ms,
      };

  void reset() {
    for (final buckets in [
      _buildBuckets,
      _rasterBuckets,
      _spanBuckets,
      _gapBuckets,
    ]) {
      for (var i = 0; i < buckets.length; i++) {
        buckets[i] = 0;
      }
    }
    frameCount = 0;
    framesOver8Ms = 0;
    framesOver16Ms = 0;
    framesOver32Ms = 0;
    gapsOver50Ms = 0;
    gapsOver100Ms = 0;
    maxBuildUs = 0;
    maxRasterUs = 0;
    maxSpanUs = 0;
    maxGapUs = 0;
  }

  static void _add(List<int> buckets, int valueUs) {
    var low = 0;
    var high = _bucketUpperBoundsUs.length - 1;
    while (low < high) {
      final middle = (low + high) >> 1;
      if (valueUs <= _bucketUpperBoundsUs[middle]) {
        high = middle;
      } else {
        low = middle + 1;
      }
    }
    buckets[low]++;
  }

  static int _bucketCount(List<int> buckets) =>
      buckets.fold(0, (total, count) => total + count);

  static int _percentile(
      List<int> buckets, int sampleCount, double percentile) {
    if (sampleCount == 0) return 0;
    final target = (sampleCount * percentile).ceil();
    var cumulative = 0;
    for (var i = 0; i < buckets.length; i++) {
      cumulative += buckets[i];
      if (cumulative >= target) return _bucketUpperBoundsUs[i];
    }
    return _bucketUpperBoundsUs.last;
  }
}
