import 'dart:ffi';
import 'dart:isolate';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

typedef _Report = Void Function(Int, Pointer<Uint8>, Int);

@Native<Pointer<Utf8> Function()>(symbol: 'orchard_device')
external Pointer<Utf8> _device();

@Native<Void Function(Bool)>(symbol: 'orchard_cancel')
external void _cancel(bool value);

@Native<Int Function(Int, Pointer<Utf8>, Pointer<Utf8>, Int)>(
  symbol: 'orchard_worker',
)
external int _worker(
  int port,
  Pointer<Utf8> key,
  Pointer<Utf8> cache,
  int threads,
);

@Native<
  Int Function(
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Int>,
    Pointer<Pointer<Utf8>>,
    Pointer<Float>,
    Int,
    Int,
    Int,
    Int,
    Bool,
    Pointer<NativeFunction<_Report>>,
  )
>(symbol: 'orchard_generate')
external int _generate(
  Pointer<Utf8> model,
  Pointer<Utf8> prompt,
  Pointer<Int> ports,
  Pointer<Pointer<Utf8>> keys,
  Pointer<Float> weights,
  int peers,
  int context,
  int limit,
  int threads,
  bool raw,
  Pointer<NativeFunction<_Report>> report,
);

@Native<Uint64 Function()>(symbol: 'orchard_available_memory')
external int availableComputeMemory();

@Native<
  Int Function(
    Pointer<Utf8>,
    Pointer<Uint64>,
    Int,
    Pointer<Uint64>,
    Pointer<Utf8>,
    Int,
  )
>(symbol: 'orchard_model_info')
external int _modelInfo(
  Pointer<Utf8> path,
  Pointer<Uint64> layers,
  int capacity,
  Pointer<Uint64> info,
  Pointer<Utf8> architecture,
  int architectureSize,
);

@Native<Int64 Function(Pointer<Utf8>)>(symbol: 'orchard_free_disk')
external int _freeDisk(Pointer<Utf8> path);

int freeDiskBytes(String directory) =>
    using((arena) => _freeDisk(directory.toNativeUtf8(allocator: arena)));

class ModelInfo {
  const ModelInfo({
    required this.bytes,
    required this.architecture,
    required this.layers,
    required this.shards,
    required this.vocabulary,
    required this.kvBytesPerTokenPerLayer,
  });

  final int bytes;
  final String architecture;
  final List<int> layers;
  final int shards;
  final int vocabulary;
  final int kvBytesPerTokenPerLayer;

  bool get canPlan =>
      shards < 2 &&
      kvBytesPerTokenPerLayer > 0 &&
      layers.isNotEmpty &&
      layers.every((bytes) => bytes > 0);

  int get fixedBytes =>
      max(0, bytes - layers.fold(0, (sum, bytes) => sum + bytes));
}

Future<ModelInfo> readModelInfo(String path) => Isolate.run(() {
  final bytes = File(path).lengthSync();
  return using((arena) {
    const maxLayers = 1024;
    final layers = arena<Uint64>(maxLayers);
    final info = arena<Uint64>(3);
    final arch = arena<Uint8>(128).cast<Utf8>();
    final count = _modelInfo(
      path.toNativeUtf8(allocator: arena),
      layers,
      maxLayers,
      info,
      arch,
      128,
    );
    if (count <= 0) {
      throw const FormatException('Could not read the GGUF metadata.');
    }
    return ModelInfo(
      bytes: bytes,
      architecture: arch.toDartString(),
      layers: List.generate(count, (index) => layers[index]),
      shards: info[0],
      vocabulary: info[1],
      kvBytesPerTokenPerLayer: info[2],
    );
  });
});

String computeDevice() => _device().toDartString();
void cancelGeneration() => _cancel(true);

int hostThreads(int processors) => max(1, min(6, processors ~/ 2));

Future<int> serveNativeWorker(
  int port,
  String key,
  String cache,
  int threads,
) => Isolate.run(
  () => using(
    (arena) => _worker(
      port,
      key.toNativeUtf8(allocator: arena),
      cache.toNativeUtf8(allocator: arena),
      threads,
    ),
  ),
);

typedef BridgeConfig = ({int port, String key, double weight});
typedef Generation = ({
  String model,
  String prompt,
  List<BridgeConfig> bridges,
  double hostWeight,
  int context,
  int limit,
  int threads,
  bool raw,
});

sealed class RuntimeEvent {}

final class Token extends RuntimeEvent {
  Token(this.bytes);
  final Uint8List bytes;
}

final class Stage extends RuntimeEvent {
  Stage(this.text);
  final String text;
}

final class Failed extends RuntimeEvent {
  Failed(this.text);
  final String text;
}

final class Finished extends RuntimeEvent {
  Finished(this.cancelled);
  final bool cancelled;
}

Stream<RuntimeEvent> generate(Generation request) async* {
  _cancel(false);
  final events = ReceivePort();
  final errors = ReceivePort();
  Isolate? runner;
  final errorSub = errors.listen((message) {
    events.sendPort.send(
      Failed(message is List ? message.first.toString() : message.toString()),
    );
  });
  try {
    runner = await Isolate.spawn(_runGeneration, (
      request,
      events.sendPort,
    ), onError: errors.sendPort);
    await for (final message in events) {
      final event = message as RuntimeEvent;
      yield event;
      if (event is Failed || event is Finished) return;
    }
  } finally {
    runner?.kill();
    events.close();
    await errorSub.cancel();
    errors.close();
  }
}

void _runGeneration((Generation, SendPort) arguments) {
  final (request, events) = arguments;
  using((arena) {
    final count = request.bridges.length;
    final ports = arena<Int>(count + 1);
    final keys = arena<Pointer<Utf8>>(count + 1);
    final weights = arena<Float>(count + 1);
    for (var i = 0; i < count; i++) {
      final bridge = request.bridges[i];
      ports[i] = bridge.port;
      keys[i] = bridge.key.toNativeUtf8(allocator: arena);
      weights[i] = bridge.weight;
    }
    weights[count] = request.hostWeight;
    // Native error reports are held until model and RPC cleanup has completed.
    String? error;
    final callback = NativeCallable<_Report>.isolateLocal((
      int kind,
      Pointer<Uint8> data,
      int size,
    ) {
      if (kind == 0) {
        events.send(Token(Uint8List.fromList(data.asTypedList(size))));
      } else {
        final text = data.cast<Utf8>().toDartString(length: size);
        if (kind == 1) {
          events.send(Stage(text));
        } else {
          error = text;
        }
      }
    });
    try {
      final status = _generate(
        request.model.toNativeUtf8(allocator: arena),
        request.prompt.toNativeUtf8(allocator: arena),
        ports,
        keys,
        weights,
        count,
        request.context,
        request.limit,
        request.threads,
        request.raw,
        callback.nativeFunction,
      );
      events.send(
        status == 1
            ? Failed(error ?? 'Generation failed.')
            : Finished(status == 2),
      );
    } finally {
      callback.close();
    }
  });
}
