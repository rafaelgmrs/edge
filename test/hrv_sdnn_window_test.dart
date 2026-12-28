import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_analytics/onehz.dart' show rrCoverage, kRrCoverageCeiling;
import 'package:openstrap_edge/compute/onehz_pipeline.dart';
import 'package:openstrap_edge/health/health_export.dart';

void main() {
  // 8 h night, RR drifting 800 -> 1200 ms, ±30 ms respiratory swing on top.
  final nn = <double>[];
  final times = <double>[];
  var t = 0.0;
  const n = 30000;
  for (var i = 0; i < n; i++) {
    final rr = 800 + 400 * i / n + 30 * math.sin(i * 2 * math.pi / 4);
    t += rr;
    nn.add(rr);
    times.add(t);
  }

  test('#315 windowed SDNN ignores overnight HR drift', () {
    final m = nn.reduce((a, b) => a + b) / nn.length;
    final whole = math.sqrt(
      nn.fold<double>(0, (s, x) => s + (x - m) * (x - m)) / (nn.length - 1),
    );
    final windowed = sleepSdnnIndex(nn, times)!;
    expect(whole, greaterThan(100)); // the drift the old export carried
    expect(windowed, inInclusiveRange(20, 25)); // ~ the 30 ms swing's SD
  });

  test('a thin window across a dropout does not join the mean', () {
    final withEdge = [...nn, 300.0, 2000.0, 300.0];
    final edgeTimes = [...times, t + 3.6e6, t + 3.6e6 + 2000, t + 3.6e6 + 2300];
    expect(sleepSdnnIndex(withEdge, edgeTimes), sleepSdnnIndex(nn, times));
    expect(sleepSdnnIndex(const [800, 810], const [800, 1610]), isNull);
  });

  group('#1146 per-window over-count refusal', () {
    // The night above with one ~20-minute stretch holding a second beat at
    // every timestamp, 150 ms longer: diluted by the rest of the night, the
    // whole-night coverage stays under the ceiling, so only a per-window
    // check sees it.
    List<List<double>> doubled() {
      final outRr = <double>[], outTs = <double>[];
      for (var i = 0; i < nn.length; i++) {
        outRr.add(nn[i]);
        outTs.add(times[i]);
        if (i >= 15000 && i < 16200) {
          outRr.add(nn[i] + 150);
          outTs.add(times[i]);
        }
      }
      return [outRr, outTs];
    }

    test('the doubled night stays under the whole-night ceiling', () {
      final d = doubled();
      final cov = rrCoverage(d[0], d[1])!;
      expect(cov.coverage, lessThan(kRrCoverageCeiling));
    });

    test('raw beats on a clean night change nothing', () {
      expect(
        sleepSdnnIndex(nn, times, rawRrMs: nn, rawRrTsMs: times),
        sleepSdnnIndex(nn, times),
      );
    });

    test('the doubled stretch is left out, as the headline leaves it out', () {
      final d = doubled();
      final clean = sleepSdnnIndex(nn, times)!;
      final unguarded = sleepSdnnIndex(d[0], d[1])!;
      final guarded =
          sleepSdnnIndex(d[0], d[1], rawRrMs: d[0], rawRrTsMs: d[1])!;
      // Without the check the doubled windows inflate the value.
      expect(unguarded - clean, greaterThan(1.0));
      // With it, only clean windows remain: the value is the clean night's,
      // less the handful of windows the stretch covered.
      expect((guarded - clean).abs(), lessThan(0.5));
    });

    test('a short last window is judged on the time it had', () {
      // A clean last window cut by the session end must not look
      // over-counted just because it is shorter than five minutes.
      final endMs = times.last + 1;
      expect(
        sleepSdnnIndex(nn, times,
            rawRrMs: nn, rawRrTsMs: times, endMs: endMs),
        sleepSdnnIndex(nn, times),
      );
    });

    test('the beat-time band matches analytics rrCoverage', () {
      // rrCoverage counts the same 300..2400 ms intervals as beat-time; if
      // analytics moves that band, this fails before the two checks drift.
      double summed(double probe) {
        final rr = [for (var i = 0; i < 700; i++) 1000.0, probe];
        final ts = [for (var i = 0; i < 701; i++) (i + 1) * 1000.0];
        return rrCoverage(rr, ts)!.sumRrSec;
      }
      final base = summed(0);
      for (final probe in [299.0, 300.0, 2400.0, 2401.0]) {
        final counted = summed(probe) > base;
        expect(sdnnWindowRrCounts(probe), counted, reason: '$probe ms');
      }
    });
  });

  test('Apple export writes sdnn_window, never the whole-night sdnn', () {
    final b = <String, dynamic>{
      'scalars': <String, Object?>{'sdnn': 197.0, 'sdnn_window': 52.4, 'rmssd': 96.0},
      'clinical': {
        'hrv_time': {
          'value': {'sdnn_ms': 197.0, 'sdnn_index_ms': 55.0},
        },
      },
    };
    expect(healthHrvExportValue(b, apple: true), 52.4);
    expect(healthHrvExportValue(b, apple: false), 96.0);
    // A refused sdnn_window stays absent, no fallback to the index.
    (b['scalars'] as Map)['sdnn_window'] = null;
    expect(healthHrvExportValue(b, apple: true), isNull);
    // A bundle derived before sdnn_window: its stored SDNN index.
    (b['scalars'] as Map).remove('sdnn_window');
    expect(healthHrvExportValue(b, apple: true), 55.0);
    b.remove('clinical');
    expect(healthHrvExportValue(b, apple: true), isNull);
  });
}
