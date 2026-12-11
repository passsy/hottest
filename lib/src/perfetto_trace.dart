import 'dart:convert';
import 'dart:typed_data';

/// A single resolved stack frame from a Perfetto CPU profile.
class PerfettoFrame {
  const PerfettoFrame({required this.name, this.mappingPaths = const [], this.relPc = 0});

  final String name;
  final List<String> mappingPaths;
  final int relPc;

  /// Formats this frame for `worker_<id>.json`, matching Dart VM's
  /// `getCpuSamples` naming (`Class.method (file.dart)` or `native fn`).
  String toProfileName() {
    if (mappingPaths.isEmpty) {
      return 'native $name';
    }
    final first = mappingPaths.first;
    final location = first.split('/').last;
    final file = location.replaceFirst(RegExp(r':\d+(?::\d+)?$'), '');
    return '$name ($file)';
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    if (other is! PerfettoFrame || name != other.name || relPc != other.relPc) {
      return false;
    }
    if (mappingPaths.length != other.mappingPaths.length) {
      return false;
    }
    for (var i = 0; i < mappingPaths.length; i++) {
      if (mappingPaths[i] != other.mappingPaths[i]) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(name, relPc, Object.hashAll(mappingPaths));
}

/// One CPU sample decoded from `getPerfettoCpuSamples`.
///
/// [stack] is ordered root-to-leaf (the leaf at [stack.last] is the executing
/// function), matching Perfetto's `Callstack.frame_ids` convention.
typedef PerfettoSample = ({int timestampNs, int pid, int tid, List<PerfettoFrame> stack});

/// A timed span rendered as a Perfetto `TrackEvent` slice, with optional
/// nested [children] drawn underneath it on the same track.
class PerfettoSlice {
  const PerfettoSlice({required this.name, required this.startNs, required this.endNs, this.children = const []});

  final String name;
  final int startNs;
  final int endNs;
  final List<PerfettoSlice> children;
}

/// All CPU samples and timeline slices collected for one worker process.
typedef PerfettoWorkerTrace = ({int workerId, int pid, List<PerfettoSample> samples, List<PerfettoSlice> slices});

/// Decodes `PerfSample` packets from a Perfetto protobuf [trace] (such as the
/// payload returned by the Dart VM service's `getPerfettoCpuSamples`).
List<PerfettoSample> decodePerfettoSamples(Uint8List trace) {
  final samples = <PerfettoSample>[];
  final sequences = <int, _InternTables>{};
  var offset = 0;
  while (offset < trace.length) {
    final (tag, afterTag) = _readVarint(trace, offset);
    final fieldNumber = tag >> 3;
    final wireType = tag & 7;
    if (wireType == 2) {
      final (length, start) = _readVarint(trace, afterTag);
      offset = start + length;
      if (fieldNumber != 1) {
        continue;
      }
      _decodeTracePacket(Uint8List.sublistView(trace, start, offset), sequences, samples);
    } else {
      offset = _skipField(trace, afterTag, wireType);
    }
  }
  return samples;
}

/// Encodes [coordinatorSlices] and [workers] into a compact, self-contained
/// Perfetto trace.
///
/// Only the strings, mappings, frames, and callstacks actually referenced by
/// [workers]' samples are interned, avoiding the Dart VM's per-drain dump of
/// every loaded function in the isolate group. All packets use monotonic
/// nanoseconds on Perfetto's default trace clock (without `ClockSnapshot` or
/// `timestamp_clock_id`), preventing clock-domain mismatch warnings.
Uint8List encodePerfettoTrace({
  List<PerfettoSlice> coordinatorSlices = const [],
  List<PerfettoWorkerTrace> workers = const [],
}) {
  final out = BytesBuilder(copy: false);
  const sequenceId = 1;
  const coordinatorTrackUuid = 1;

  final sortedWorkers = [...workers]..sort((a, b) => a.workerId.compareTo(b.workerId));

  // 1. Track descriptors: top-level coordinator phases, then each worker
  // process with a child "Tests" slice track.
  if (coordinatorSlices.isNotEmpty) {
    _writePacket(out, _encodeTrackDescriptorPacket(uuid: coordinatorTrackUuid, name: 'hottest'));
  }
  final workerTestsTrackUuid = <int, int>{};
  var nextUuid = 2;
  for (final worker in sortedWorkers) {
    final processUuid = nextUuid++;
    _writePacket(
      out,
      _encodeProcessTrackDescriptorPacket(
        uuid: processUuid,
        pid: worker.pid,
        processName: 'Worker ${worker.workerId}',
        sortIndex: worker.workerId,
      ),
    );
    if (worker.slices.isNotEmpty) {
      final testsUuid = nextUuid++;
      workerTestsTrackUuid[worker.workerId] = testsUuid;
      _writePacket(out, _encodeTrackDescriptorPacket(uuid: testsUuid, parentUuid: processUuid, name: 'Tests'));
    }
  }

  // 2. Deduplicated interned tables containing only frames actually sampled.
  final interner = _InternEncoder();
  final encodedSamples = <({int timestampNs, int pid, int tid, int callstackIid})>[];
  for (final worker in sortedWorkers) {
    for (final sample in worker.samples) {
      final callstackIid = interner.internCallstack(sample.stack);
      encodedSamples.add((
        timestampNs: sample.timestampNs,
        pid: sample.pid,
        tid: sample.tid,
        callstackIid: callstackIid,
      ));
    }
  }
  if (encodedSamples.isNotEmpty) {
    _writePacket(out, _encodeInternedDataPacket(sequenceId, interner.encode()));
  }

  // 3. Collect all timestamped packets (TrackEvents and PerfSamples) and sort
  // by timestamp while keeping nested begin/end pairs strictly ordered.
  final timed = <({int timestampNs, int order, Uint8List packet})>[];
  var nextOrder = 0;

  void addSliceEvents(int trackUuid, List<PerfettoSlice> slices, {int? minNs, int? maxNs}) {
    final ordered = [...slices]..sort((a, b) => a.startNs.compareTo(b.startNs));
    var cursorNs = minNs;
    for (final slice in ordered) {
      var startNs = slice.startNs;
      var endNs = slice.endNs;
      if (cursorNs != null && startNs < cursorNs) {
        startNs = cursorNs;
      }
      if (maxNs != null && startNs > maxNs) {
        startNs = maxNs;
      }
      if (endNs < startNs) {
        endNs = startNs;
      }
      if (maxNs != null && endNs > maxNs) {
        endNs = maxNs;
      }
      timed.add((
        timestampNs: startNs,
        order: nextOrder++,
        packet: _encodeTrackEventPacket(
          sequenceId: sequenceId,
          timestampNs: startNs,
          trackUuid: trackUuid,
          isBegin: true,
          name: slice.name,
        ),
      ));
      if (slice.children.isNotEmpty) {
        addSliceEvents(trackUuid, slice.children, minNs: startNs, maxNs: endNs);
      }
      timed.add((
        timestampNs: endNs,
        order: nextOrder++,
        packet: _encodeTrackEventPacket(
          sequenceId: sequenceId,
          timestampNs: endNs,
          trackUuid: trackUuid,
          isBegin: false,
        ),
      ));
      cursorNs = endNs;
    }
  }

  if (coordinatorSlices.isNotEmpty) {
    addSliceEvents(coordinatorTrackUuid, coordinatorSlices);
  }
  for (final worker in sortedWorkers) {
    final testsUuid = workerTestsTrackUuid[worker.workerId];
    if (testsUuid != null) {
      addSliceEvents(testsUuid, worker.slices);
    }
  }
  for (final sample in encodedSamples) {
    timed.add((
      timestampNs: sample.timestampNs,
      order: nextOrder++,
      packet: _encodePerfSamplePacket(
        sequenceId: sequenceId,
        timestampNs: sample.timestampNs,
        pid: sample.pid,
        tid: sample.tid,
        callstackIid: sample.callstackIid,
      ),
    ));
  }

  timed.sort((a, b) {
    final byTime = a.timestampNs.compareTo(b.timestampNs);
    return byTime != 0 ? byTime : a.order.compareTo(b.order);
  });
  for (final item in timed) {
    _writePacket(out, item.packet);
  }
  return out.takeBytes();
}

class _InternTables {
  final Map<int, String> functionNames = {};
  final Map<int, String> mappingPaths = {};
  final Map<int, List<int>> mappings = {};
  final Map<int, ({int? functionNameId, int? mappingId, int relPc})> frames = {};
  final Map<int, List<int>> callstacks = {};

  void clear() {
    functionNames.clear();
    mappingPaths.clear();
    mappings.clear();
    frames.clear();
    callstacks.clear();
  }
}

void _decodeTracePacket(Uint8List packet, Map<int, _InternTables> sequences, List<PerfettoSample> out) {
  var timestampNs = 0;
  var sequenceId = 0;
  var sequenceFlags = 0;
  final internBlobs = <Uint8List>[];
  final sampleBlobs = <Uint8List>[];

  var at = 0;
  while (at < packet.length) {
    final (tag, afterTag) = _readVarint(packet, at);
    final fieldNumber = tag >> 3;
    final wireType = tag & 7;
    if (wireType == 0) {
      final (value, next) = _readVarint(packet, afterTag);
      at = next;
      switch (fieldNumber) {
        case 8:
          timestampNs = value;
        case 10:
          sequenceId = value;
        case 13:
          sequenceFlags = value;
      }
    } else if (wireType == 2) {
      final (length, start) = _readVarint(packet, afterTag);
      at = start + length;
      if (fieldNumber == 12) {
        internBlobs.add(Uint8List.sublistView(packet, start, at));
      } else if (fieldNumber == 66) {
        sampleBlobs.add(Uint8List.sublistView(packet, start, at));
      }
    } else {
      at = _skipField(packet, afterTag, wireType);
    }
  }

  final tables = sequences.putIfAbsent(sequenceId, _InternTables.new);
  if ((sequenceFlags & 1) != 0) {
    tables.clear();
  }
  for (final blob in internBlobs) {
    _decodeInternedData(blob, tables);
  }
  for (final blob in sampleBlobs) {
    final (pid, tid, callstackIid) = _decodePerfSample(blob);
    final frameIds = tables.callstacks[callstackIid] ?? const <int>[];
    final stack = <PerfettoFrame>[];
    for (final frameId in frameIds) {
      final frame = tables.frames[frameId];
      if (frame == null) {
        continue;
      }
      final name = tables.functionNames[frame.functionNameId] ?? '<unknown>';
      final pathIds = frame.mappingId == null ? const <int>[] : (tables.mappings[frame.mappingId] ?? const <int>[]);
      final paths = [
        for (final pathId in pathIds)
          if (tables.mappingPaths[pathId] case final path?) path,
      ];
      stack.add(PerfettoFrame(name: name, mappingPaths: paths, relPc: frame.relPc));
    }
    out.add((timestampNs: timestampNs, pid: pid, tid: tid, stack: stack));
  }
}

void _decodeInternedData(Uint8List data, _InternTables tables) {
  var at = 0;
  while (at < data.length) {
    final (tag, afterTag) = _readVarint(data, at);
    final fieldNumber = tag >> 3;
    final wireType = tag & 7;
    if (wireType != 2) {
      at = _skipField(data, afterTag, wireType);
      continue;
    }
    final (length, start) = _readVarint(data, afterTag);
    at = start + length;
    final sub = Uint8List.sublistView(data, start, at);
    switch (fieldNumber) {
      case 5: // function_names
        final (iid, str) = _decodeInternedString(sub);
        if (iid != null) {
          tables.functionNames[iid] = str;
        }
      case 17: // mapping_paths
        final (iid, str) = _decodeInternedString(sub);
        if (iid != null) {
          tables.mappingPaths[iid] = str;
        }
      case 19: // mappings
        final (iid, pathIds) = _decodeMapping(sub);
        if (iid != null) {
          tables.mappings[iid] = pathIds;
        }
      case 6: // frames
        final (iid, fnId, mapId, relPc) = _decodeFrame(sub);
        if (iid != null) {
          tables.frames[iid] = (functionNameId: fnId, mappingId: mapId, relPc: relPc);
        }
      case 7: // callstacks
        final (iid, frameIds) = _decodeCallstack(sub);
        if (iid != null) {
          tables.callstacks[iid] = frameIds;
        }
    }
  }
}

(int?, String) _decodeInternedString(Uint8List data) {
  int? iid;
  var value = '';
  var at = 0;
  while (at < data.length) {
    final (tag, afterTag) = _readVarint(data, at);
    final fieldNumber = tag >> 3;
    final wireType = tag & 7;
    if (fieldNumber == 1 && wireType == 0) {
      final (v, next) = _readVarint(data, afterTag);
      iid = v;
      at = next;
    } else if (fieldNumber == 2 && wireType == 2) {
      final (length, start) = _readVarint(data, afterTag);
      at = start + length;
      value = utf8.decode(Uint8List.sublistView(data, start, at), allowMalformed: true);
    } else {
      at = _skipField(data, afterTag, wireType);
    }
  }
  return (iid, value);
}

(int?, List<int>) _decodeMapping(Uint8List data) {
  int? iid;
  final pathIds = <int>[];
  var at = 0;
  while (at < data.length) {
    final (tag, afterTag) = _readVarint(data, at);
    final fieldNumber = tag >> 3;
    final wireType = tag & 7;
    if (fieldNumber == 1 && wireType == 0) {
      final (v, next) = _readVarint(data, afterTag);
      iid = v;
      at = next;
    } else if (fieldNumber == 7 && wireType == 0) {
      final (v, next) = _readVarint(data, afterTag);
      pathIds.add(v);
      at = next;
    } else if (fieldNumber == 7 && wireType == 2) {
      final (length, start) = _readVarint(data, afterTag);
      at = start + length;
      _readPackedVarints(data, start, at, pathIds);
    } else {
      at = _skipField(data, afterTag, wireType);
    }
  }
  return (iid, pathIds);
}

(int?, int?, int?, int) _decodeFrame(Uint8List data) {
  int? iid;
  int? functionNameId;
  int? mappingId;
  var relPc = 0;
  var at = 0;
  while (at < data.length) {
    final (tag, afterTag) = _readVarint(data, at);
    final fieldNumber = tag >> 3;
    final wireType = tag & 7;
    if (wireType == 0) {
      final (v, next) = _readVarint(data, afterTag);
      at = next;
      switch (fieldNumber) {
        case 1:
          iid = v;
        case 2:
          functionNameId = v;
        case 3:
          mappingId = v;
        case 4:
          relPc = v;
      }
    } else {
      at = _skipField(data, afterTag, wireType);
    }
  }
  return (iid, functionNameId, mappingId, relPc);
}

(int?, List<int>) _decodeCallstack(Uint8List data) {
  int? iid;
  final frameIds = <int>[];
  var at = 0;
  while (at < data.length) {
    final (tag, afterTag) = _readVarint(data, at);
    final fieldNumber = tag >> 3;
    final wireType = tag & 7;
    if (fieldNumber == 1 && wireType == 0) {
      final (v, next) = _readVarint(data, afterTag);
      iid = v;
      at = next;
    } else if (fieldNumber == 2 && wireType == 0) {
      final (v, next) = _readVarint(data, afterTag);
      frameIds.add(v);
      at = next;
    } else if (fieldNumber == 2 && wireType == 2) {
      final (length, start) = _readVarint(data, afterTag);
      at = start + length;
      _readPackedVarints(data, start, at, frameIds);
    } else {
      at = _skipField(data, afterTag, wireType);
    }
  }
  return (iid, frameIds);
}

(int, int, int) _decodePerfSample(Uint8List data) {
  var pid = 0;
  var tid = 0;
  var callstackIid = 0;
  var at = 0;
  while (at < data.length) {
    final (tag, afterTag) = _readVarint(data, at);
    final fieldNumber = tag >> 3;
    final wireType = tag & 7;
    if (wireType == 0) {
      final (v, next) = _readVarint(data, afterTag);
      at = next;
      switch (fieldNumber) {
        case 2:
          pid = v;
        case 3:
          tid = v;
        case 4:
          callstackIid = v;
      }
    } else {
      at = _skipField(data, afterTag, wireType);
    }
  }
  return (pid, tid, callstackIid);
}

class _InternEncoder {
  final Map<String, int> _functionNames = {};
  final Map<String, int> _mappingPaths = {};
  final Map<String, ({int iid, List<int> pathIds})> _mappings = {};
  final Map<PerfettoFrame, ({int iid, int fnIid, int? mapIid, int relPc})> _frames = {};
  final Map<String, ({int iid, List<int> frameIds})> _callstacks = {};

  int _internFunctionName(String name) => _functionNames.putIfAbsent(name, () => _functionNames.length + 1);

  int _internMappingPath(String path) => _mappingPaths.putIfAbsent(path, () => _mappingPaths.length + 1);

  int _internMapping(List<String> paths) {
    final pathIds = [for (final p in paths) _internMappingPath(p)];
    final key = pathIds.join(',');
    return _mappings.putIfAbsent(key, () => (iid: _mappings.length + 1, pathIds: pathIds)).iid;
  }

  int _internFrame(PerfettoFrame frame) {
    final existing = _frames[frame];
    if (existing != null) {
      return existing.iid;
    }
    final fnIid = _internFunctionName(frame.name);
    final mapIid = frame.mappingPaths.isEmpty ? null : _internMapping(frame.mappingPaths);
    final iid = _frames.length + 1;
    _frames[frame] = (iid: iid, fnIid: fnIid, mapIid: mapIid, relPc: frame.relPc);
    return iid;
  }

  int internCallstack(List<PerfettoFrame> stack) {
    final frameIds = [for (final frame in stack) _internFrame(frame)];
    final key = frameIds.join(',');
    return _callstacks.putIfAbsent(key, () => (iid: _callstacks.length + 1, frameIds: frameIds)).iid;
  }

  Uint8List encode() {
    final out = BytesBuilder(copy: false);
    for (final MapEntry(key: str, value: iid) in _functionNames.entries) {
      _writeBytesField(out, 5, _encodeInternedString(iid, str));
    }
    for (final MapEntry(key: str, value: iid) in _mappingPaths.entries) {
      _writeBytesField(out, 17, _encodeInternedString(iid, str));
    }
    for (final (:iid, :pathIds) in _mappings.values) {
      final mapping = BytesBuilder(copy: false);
      _writeVarintField(mapping, 1, iid);
      for (final pathId in pathIds) {
        _writeVarintField(mapping, 7, pathId);
      }
      _writeBytesField(out, 19, mapping.takeBytes());
    }
    for (final (:iid, :fnIid, :mapIid, :relPc) in _frames.values) {
      final frame = BytesBuilder(copy: false);
      _writeVarintField(frame, 1, iid);
      _writeVarintField(frame, 2, fnIid);
      if (mapIid != null) {
        _writeVarintField(frame, 3, mapIid);
      }
      if (relPc != 0) {
        _writeVarintField(frame, 4, relPc);
      }
      _writeBytesField(out, 6, frame.takeBytes());
    }
    for (final (:iid, :frameIds) in _callstacks.values) {
      final callstack = BytesBuilder(copy: false);
      _writeVarintField(callstack, 1, iid);
      for (final frameId in frameIds) {
        _writeVarintField(callstack, 2, frameId);
      }
      _writeBytesField(out, 7, callstack.takeBytes());
    }
    return out.takeBytes();
  }
}

Uint8List _encodeInternedString(int iid, String value) {
  final out = BytesBuilder(copy: false);
  _writeVarintField(out, 1, iid);
  _writeStringField(out, 2, value);
  return out.takeBytes();
}

Uint8List _encodeTrackDescriptorPacket({required int uuid, required String name, int? parentUuid}) {
  final desc = BytesBuilder(copy: false);
  _writeVarintField(desc, 1, uuid);
  _writeStringField(desc, 2, name);
  if (parentUuid != null) {
    _writeVarintField(desc, 5, parentUuid);
  }
  final packet = BytesBuilder(copy: false);
  _writeBytesField(packet, 60, desc.takeBytes());
  return packet.takeBytes();
}

Uint8List _encodeProcessTrackDescriptorPacket({
  required int uuid,
  required int pid,
  required String processName,
  required int sortIndex,
}) {
  final process = BytesBuilder(copy: false);
  _writeVarintField(process, 1, pid);
  _writeVarintField(process, 3, sortIndex);
  _writeStringField(process, 6, processName);
  final desc = BytesBuilder(copy: false);
  _writeVarintField(desc, 1, uuid);
  _writeBytesField(desc, 3, process.takeBytes());
  final packet = BytesBuilder(copy: false);
  _writeBytesField(packet, 60, desc.takeBytes());
  return packet.takeBytes();
}

Uint8List _encodeInternedDataPacket(int sequenceId, Uint8List internedData) {
  final packet = BytesBuilder(copy: false);
  _writeVarintField(packet, 10, sequenceId);
  _writeVarintField(packet, 13, 3); // SEQ_INCREMENTAL_STATE_CLEARED | SEQ_NEEDS_INCREMENTAL_STATE
  _writeBytesField(packet, 12, internedData);
  return packet.takeBytes();
}

Uint8List _encodeTrackEventPacket({
  required int sequenceId,
  required int timestampNs,
  required int trackUuid,
  required bool isBegin,
  String? name,
}) {
  final event = BytesBuilder(copy: false);
  _writeVarintField(event, 9, isBegin ? 1 : 2); // TYPE_SLICE_BEGIN / TYPE_SLICE_END
  _writeVarintField(event, 11, trackUuid);
  if (isBegin && name != null) {
    _writeStringField(event, 23, name);
  }
  final packet = BytesBuilder(copy: false);
  _writeVarintField(packet, 8, timestampNs);
  _writeVarintField(packet, 10, sequenceId);
  _writeBytesField(packet, 11, event.takeBytes());
  return packet.takeBytes();
}

Uint8List _encodePerfSamplePacket({
  required int sequenceId,
  required int timestampNs,
  required int pid,
  required int tid,
  required int callstackIid,
}) {
  final sample = BytesBuilder(copy: false);
  _writeVarintField(sample, 2, pid);
  _writeVarintField(sample, 3, tid);
  _writeVarintField(sample, 4, callstackIid);
  final packet = BytesBuilder(copy: false);
  _writeVarintField(packet, 8, timestampNs);
  _writeVarintField(packet, 10, sequenceId);
  _writeVarintField(packet, 13, 2); // SEQ_NEEDS_INCREMENTAL_STATE
  _writeBytesField(packet, 66, sample.takeBytes());
  return packet.takeBytes();
}

void _writePacket(BytesBuilder out, Uint8List packet) {
  _writeBytesField(out, 1, packet);
}

void _writeVarintField(BytesBuilder out, int fieldNumber, int value) {
  _writeVarint(out, (fieldNumber << 3) | 0);
  _writeVarint(out, value);
}

void _writeBytesField(BytesBuilder out, int fieldNumber, Uint8List bytes) {
  _writeVarint(out, (fieldNumber << 3) | 2);
  _writeVarint(out, bytes.length);
  out.add(bytes);
}

void _writeStringField(BytesBuilder out, int fieldNumber, String value) {
  final bytes = utf8.encode(value);
  _writeVarint(out, (fieldNumber << 3) | 2);
  _writeVarint(out, bytes.length);
  out.add(bytes);
}

void _writeVarint(BytesBuilder out, int input) {
  var value = input;
  while ((value & ~0x7f) != 0) {
    out.addByte((value & 0x7f) | 0x80);
    value = value >>> 7;
  }
  out.addByte(value);
}

(int, int) _readVarint(Uint8List bytes, int start) {
  var at = start;
  var value = 0;
  var shift = 0;
  while (true) {
    final byte = bytes[at++];
    value |= (byte & 0x7f) << shift;
    if (byte < 0x80) {
      return (value, at);
    }
    shift += 7;
  }
}

void _readPackedVarints(Uint8List bytes, int start, int end, List<int> out) {
  var at = start;
  while (at < end) {
    final (value, next) = _readVarint(bytes, at);
    out.add(value);
    at = next;
  }
}

int _skipField(Uint8List bytes, int start, int wireType) {
  return switch (wireType) {
    0 => _readVarint(bytes, start).$2,
    1 => start + 8,
    2 => () {
      final (length, bodyStart) = _readVarint(bytes, start);
      return bodyStart + length;
    }(),
    5 => start + 4,
    _ => throw FormatException('Unsupported protobuf wire type in Perfetto trace: $wireType'),
  };
}
