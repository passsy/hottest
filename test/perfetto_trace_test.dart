import 'dart:convert';
import 'dart:typed_data';

import 'package:hottest/src/perfetto_trace.dart';
import 'package:test/test.dart';

void main() {
  test('PerfettoFrame.toProfileName formats Dart and native frames', () {
    expect(
      const PerfettoFrame(
        name: '_HashMap._addEntry',
        mappingPaths: ['org-dartlang-sdk:///sdk/lib/_internal/vm_shared/lib/collection_patch.dart:227:3'],
      ).toProfileName(),
      '_HashMap._addEntry (collection_patch.dart)',
    );
    expect(
      const PerfettoFrame(
        name: 'firstFileWork',
        mappingPaths: ['file:///tmp/fixture/lib/work.dart:44:1'],
      ).toProfileName(),
      'firstFileWork (work.dart)',
    );
    expect(const PerfettoFrame(name: '__psynch_cvwait').toProfileName(), 'native __psynch_cvwait');
  });

  test('encodePerfettoTrace round-trips samples and deduplicates across workers', () {
    const sharedFrame = PerfettoFrame(name: 'sharedHelper', mappingPaths: ['package:demo/helper.dart:12:3'], relPc: 42);
    const nativeFrame = PerfettoFrame(name: 'dart::VM');
    const worker0Leaf = PerfettoFrame(name: 'workA', mappingPaths: ['file:///a_test.dart:10:1']);
    const worker1Leaf = PerfettoFrame(name: 'workB', mappingPaths: ['file:///b_test.dart:20:1']);

    final encoded = encodePerfettoTrace(
      coordinatorSlices: const [
        PerfettoSlice(name: 'scan', startNs: 1000, endNs: 2000),
        PerfettoSlice(name: 'tests', startNs: 2000, endNs: 6000),
      ],
      workers: const [
        (
          workerId: 0,
          pid: 1001,
          samples: [
            (timestampNs: 3500, pid: 1001, tid: 10, stack: [sharedFrame, worker0Leaf]),
            (timestampNs: 2500, pid: 1001, tid: 10, stack: [sharedFrame, nativeFrame]),
          ],
          slices: [
            PerfettoSlice(
              name: 'test/a_test.dart',
              startNs: 2100,
              endNs: 4000,
              children: [
                PerfettoSlice(name: 'spawn & declare', startNs: 2100, endNs: 2400),
                PerfettoSlice(name: 'first test', startNs: 2400, endNs: 3800),
              ],
            ),
          ],
        ),
        (
          workerId: 1,
          pid: 1002,
          samples: [
            (timestampNs: 3000, pid: 1002, tid: 20, stack: [sharedFrame, worker1Leaf]),
          ],
          slices: [PerfettoSlice(name: 'test/b_test.dart', startNs: 2200, endNs: 4500)],
        ),
      ],
    );

    // Samples decode back in timestamp order with identical frames.
    final decoded = decodePerfettoSamples(encoded);
    expect(decoded, hasLength(3));
    expect([for (final s in decoded) s.timestampNs], [2500, 3000, 3500]);
    expect(decoded[0].pid, 1001);
    expect(decoded[0].stack, [sharedFrame, nativeFrame]);
    expect(decoded[1].pid, 1002);
    expect(decoded[1].stack, [sharedFrame, worker1Leaf]);
    expect(decoded[2].pid, 1001);
    expect(decoded[2].stack, [sharedFrame, worker0Leaf]);

    // Inspect raw protobuf packets: no clock snapshots or timestamp_clock_id,
    // single deduplicated InternedData packet, named processes and slices.
    final inspected = _inspectTrace(encoded);
    expect(inspected.clockSnapshotCount, 0);
    expect(inspected.timestampClockIdCount, 0);
    expect(inspected.internedPacketCount, 1);
    expect(inspected.internedFunctionNames, 4); // sharedHelper, dart::VM, workA, workB — once each.
    expect(inspected.processNames, containsAll(['Worker 0', 'Worker 1']));
    expect(inspected.trackNames, containsAll(['hottest', 'Tests']));
    expect(
      inspected.sliceNames,
      containsAll(['scan', 'tests', 'test/a_test.dart', 'spawn & declare', 'first test', 'test/b_test.dart']),
    );
    expect(inspected.sliceBegins, inspected.sliceEnds);
    expect(inspected.outOfOrderTimestamps, 0);
  });

  test('encodePerfettoTrace clamps equal and nested timestamps cleanly', () {
    final encoded = encodePerfettoTrace(
      workers: const [
        (
          workerId: 0,
          pid: 42,
          samples: [],
          slices: [
            PerfettoSlice(
              name: 'test/zero_test.dart',
              startNs: 5000,
              endNs: 5000,
              children: [
                // Out-of-bounds child timestamps are clamped to the parent.
                PerfettoSlice(name: 'clamped child', startNs: 4900, endNs: 5200),
              ],
            ),
          ],
        ),
      ],
    );

    final inspected = _inspectTrace(encoded);
    expect(inspected.sliceBegins, 2);
    expect(inspected.sliceEnds, 2);
    expect(inspected.unbalancedSlices, 0);
    expect(inspected.outOfOrderTimestamps, 0);
  });
}

({
  int clockSnapshotCount,
  int timestampClockIdCount,
  int internedPacketCount,
  int internedFunctionNames,
  List<String> processNames,
  List<String> trackNames,
  List<String> sliceNames,
  int sliceBegins,
  int sliceEnds,
  int unbalancedSlices,
  int outOfOrderTimestamps,
})
_inspectTrace(Uint8List bytes) {
  var clockSnapshotCount = 0;
  var timestampClockIdCount = 0;
  var internedPacketCount = 0;
  var internedFunctionNames = 0;
  final processNames = <String>[];
  final trackNames = <String>[];
  final sliceNames = <String>[];
  var sliceBegins = 0;
  var sliceEnds = 0;
  var unbalancedSlices = 0;
  var outOfOrderTimestamps = 0;
  int? lastTimestamp;
  final depthByTrack = <int, int>{};

  for (final (fn, _, value) in _readFields(bytes)) {
    if (fn != 1 || value is! Uint8List) {
      continue;
    }
    for (final (pfn, _, pvalue) in _readFields(value)) {
      if (pfn == 6) {
        clockSnapshotCount++;
      } else if (pfn == 58) {
        timestampClockIdCount++;
      } else if (pfn == 8 && pvalue is int) {
        if (lastTimestamp != null && pvalue < lastTimestamp) {
          outOfOrderTimestamps++;
        }
        lastTimestamp = pvalue;
      } else if (pfn == 12 && pvalue is Uint8List) {
        internedPacketCount++;
        for (final (ifn, _, _) in _readFields(pvalue)) {
          if (ifn == 5) {
            internedFunctionNames++;
          }
        }
      } else if (pfn == 60 && pvalue is Uint8List) {
        for (final (dfn, _, dvalue) in _readFields(pvalue)) {
          if (dfn == 2 && dvalue is Uint8List) {
            trackNames.add(utf8.decode(dvalue));
          } else if (dfn == 3 && dvalue is Uint8List) {
            for (final (procfn, _, procval) in _readFields(dvalue)) {
              if (procfn == 6 && procval is Uint8List) {
                processNames.add(utf8.decode(procval));
              }
            }
          }
        }
      } else if (pfn == 11 && pvalue is Uint8List) {
        int? type;
        int? trackUuid;
        String? name;
        for (final (efn, _, evalue) in _readFields(pvalue)) {
          if (efn == 9 && evalue is int) {
            type = evalue;
          } else if (efn == 11 && evalue is int) {
            trackUuid = evalue;
          } else if (efn == 23 && evalue is Uint8List) {
            name = utf8.decode(evalue);
          }
        }
        if (type == 1) {
          sliceBegins++;
          if (name != null) {
            sliceNames.add(name);
          }
          if (trackUuid != null) {
            depthByTrack.update(trackUuid, (v) => v + 1, ifAbsent: () => 1);
          }
        } else if (type == 2) {
          sliceEnds++;
          if (trackUuid != null) {
            final depth = (depthByTrack[trackUuid] ?? 0) - 1;
            if (depth < 0) {
              unbalancedSlices++;
            }
            depthByTrack[trackUuid] = depth;
          }
        }
      }
    }
  }
  for (final depth in depthByTrack.values) {
    if (depth != 0) {
      unbalancedSlices += depth.abs();
    }
  }
  return (
    clockSnapshotCount: clockSnapshotCount,
    timestampClockIdCount: timestampClockIdCount,
    internedPacketCount: internedPacketCount,
    internedFunctionNames: internedFunctionNames,
    processNames: processNames,
    trackNames: trackNames,
    sliceNames: sliceNames,
    sliceBegins: sliceBegins,
    sliceEnds: sliceEnds,
    unbalancedSlices: unbalancedSlices,
    outOfOrderTimestamps: outOfOrderTimestamps,
  );
}

List<(int, int, Object)> _readFields(Uint8List bytes) {
  final out = <(int, int, Object)>[];
  var at = 0;
  (int, int) varint(int start) {
    var pos = start;
    var value = 0;
    var shift = 0;
    while (true) {
      final b = bytes[pos++];
      value |= (b & 0x7f) << shift;
      if (b < 0x80) {
        return (value, pos);
      }
      shift += 7;
    }
  }

  while (at < bytes.length) {
    final (tag, afterTag) = varint(at);
    final fn = tag >> 3;
    final wt = tag & 7;
    switch (wt) {
      case 0:
        final (v, next) = varint(afterTag);
        out.add((fn, wt, v));
        at = next;
      case 1:
        out.add((fn, wt, Uint8List.sublistView(bytes, afterTag, afterTag + 8)));
        at = afterTag + 8;
      case 2:
        final (len, start) = varint(afterTag);
        out.add((fn, wt, Uint8List.sublistView(bytes, start, start + len)));
        at = start + len;
      case 5:
        out.add((fn, wt, Uint8List.sublistView(bytes, afterTag, afterTag + 4)));
        at = afterTag + 4;
      default:
        throw FormatException('Unsupported wire type $wt');
    }
  }
  return out;
}
