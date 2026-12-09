// ignore_for_file: implementation_imports
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:stream_channel/isolate_channel.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test_api/src/backend/remote_exception.dart';

/// The channel `spawnHybridUri` and `spawnHybridCode` send their requests
/// to, which `dart test` provides in its runner. Here the worker answers
/// them itself, with an isolate per request.
MultiChannel<Object?> get hybridChannel => _hybridChannel ??= _connect();
MultiChannel<Object?>? _hybridChannel;

MultiChannel<Object?> _connect() {
  final controller = StreamChannelController<Object?>(sync: true);
  final runner = MultiChannel<Object?>(controller.foreign);
  runner.stream.listen((message) {
    if (message is! Map || message['type'] != 'spawn-hybrid-uri') {
      return;
    }
    final channel = runner.virtualChannel(message['channel'] as int);
    _spawn(message['url'] as String, message['message']).pipe(channel);
  });
  return MultiChannel<Object?>(controller.local);
}

/// The test file whose test runs, which relative URLs resolve against.
String? hybridTestFile;

StreamChannel<Object?> _spawn(String url, Object? message) {
  return StreamChannelCompleter.fromFuture(() async {
    final port = ReceivePort();
    final onExit = ReceivePort();
    try {
      final resolved = await _resolve(url);
      final code =
          '''
import "package:test_core/src/runner/hybrid_listener.dart";
import "${resolved.replaceAll(r'$', '%24')}" as lib;
void main(_, List data) => listen(() => lib.hybridMain, data);
''';
      final isolate = await Isolate.spawnUri(
        Uri.dataFromString(code, mimeType: 'application/dart'),
        const [],
        [port.sendPort, message],
        packageConfig: await Isolate.packageConfig,
        onExit: onExit.sendPort,
      );
      final disconnected = Completer<void>();
      onExit.listen((_) {
        if (!disconnected.isCompleted) {
          disconnected.complete();
        }
        port.close();
        onExit.close();
      });
      final channel = IsolateChannel<Object?>.connectReceive(port);
      return StreamChannel<Object?>(
        channel.stream.takeUntil(disconnected.future),
        _KillOnClose(channel.sink, () {
          isolate.kill();
          port.close();
          onExit.close();
        }),
      );
    } on Object catch (error, stackTrace) {
      port.close();
      onExit.close();
      return StreamChannel<Object?>(
        Stream.value({'type': 'error', 'error': RemoteException.serialize(error, stackTrace)}),
        StreamController<Object?>().sink,
      );
    }
  }());
}

/// Like `dart test`: relative to the test file, or to the package root with
/// a leading slash.
Future<String> _resolve(String url) async {
  final uri = Uri.parse(url);
  switch (uri.scheme) {
    case '':
      final root = Directory.current.uri;
      if (uri.path.startsWith('/')) {
        return root.resolve(uri.path.substring(1)).toString();
      }
      return root.resolve(hybridTestFile ?? 'test/').resolveUri(uri).toString();
    case 'package':
      final resolved = await Isolate.resolvePackageUri(uri);
      if (resolved == null) {
        throw ArgumentError.value(url, 'uri', 'Could not resolve the package URI');
      }
      return resolved.toString();
    default:
      return url;
  }
}

extension<T> on Stream<T> {
  Stream<T> takeUntil(Future<void> end) {
    final controller = StreamController<T>(sync: true);
    final subscription = listen(controller.add, onError: controller.addError, onDone: controller.close);
    end.then((_) {
      subscription.cancel();
      controller.close();
    });
    return controller.stream;
  }
}

class _KillOnClose implements StreamSink<Object?> {
  _KillOnClose(this._sink, this._onClose);

  final StreamSink<Object?> _sink;
  final void Function() _onClose;

  @override
  void add(Object? event) => _sink.add(event);

  @override
  void addError(Object error, [StackTrace? stackTrace]) => _sink.addError(error, stackTrace);

  @override
  Future<void> addStream(Stream<Object?> stream) => _sink.addStream(stream);

  @override
  Future<void> close() {
    _onClose();
    return _sink.close();
  }

  @override
  Future<void> get done => _sink.done;
}
