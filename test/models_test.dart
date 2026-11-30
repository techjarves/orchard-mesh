import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orchard_mesh/models.dart';
import 'package:orchard_mesh/placement.dart';
import 'package:orchard_mesh/runtime.dart';

void main() {
  test('manual weights report the layers assigned by the native split', () {
    final model = ModelInfo(
      bytes: 300,
      architecture: 'gemma4',
      layers: List.filled(30, 10),
      shards: 0,
      vocabulary: 0,
      kvBytesPerTokenPerLayer: 0,
    );
    final result = describeLayerSplit(model, [2.5, 1, 1, 26.5]);
    expect(result.map((entry) => entry.layers), [3, 1, 1, 25]);
    expect(result.map((entry) => entry.bytes), [30, 10, 10, 250]);
  });

  test(
    'partial downloads request the remaining bytes and verify SHA-256',
    () async {
      final folder = await Directory.systemTemp.createTemp('orchard-models-');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final bytes = List<int>.generate(20, (index) => index);
      final model = CatalogModel(
        'Test model',
        'test.gguf',
        bytes.length,
        sha256.convert(bytes).toString(),
        'http://127.0.0.1:${server.port}/test.gguf',
      );
      final library = ModelLibrary(catalog: [model], directory: folder);
      const saved = 7;
      String? range;
      server.listen((request) async {
        range = request.headers.value(HttpHeaders.rangeHeader);
        final response = request.response
          ..statusCode = HttpStatus.partialContent
          ..contentLength = bytes.length - saved;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $saved-${bytes.length - 1}/${bytes.length}',
        );
        response.add(bytes.sublist(saved));
        await response.close();
      });
      try {
        await File(
          '${folder.path}/test.gguf.partial',
        ).writeAsBytes(bytes.take(saved).toList());
        await library.initialize();
        final entry = library.entries.single;
        expect(entry.phase, DownloadPhase.paused);
        expect(entry.received, saved);
        await library.download(entry);
        expect(range, 'bytes=$saved-');
        expect(entry.phase, DownloadPhase.ready, reason: entry.error);
        expect(await File(entry.path!).readAsBytes(), bytes);
        expect(
          await File('${folder.path}/test.gguf.partial').exists(),
          isFalse,
        );
      } finally {
        library.dispose();
        await server.close(force: true);
        await folder.delete(recursive: true);
      }
    },
  );

  test(
    'placement uses the host alone when it fits and assigns workers as needed',
    () {
      const mib = 1 << 20;
      final model = ModelInfo(
        bytes: 2200 * mib,
        architecture: 'qwen3',
        layers: List.filled(4, 500 * mib),
        shards: 0,
        vocabulary: 32000,
        kvBytesPerTokenPerLayer: 128,
      );
      const workers = [(id: 'a', memory: 1400 * mib, latency: 3.0)];
      final local = planPlacement(model, 256, 4 << 30, workers);
      expect(local.shares.single.id, isNull);
      expect(local.shares.single.layers, 4);
      final shared = planPlacement(model, 256, 2800 * mib, workers);
      expect(shared.fits, isTrue);
      expect(shared.shares.map((part) => part.id), ['a', null]);
      expect(shared.shares.map((part) => part.layers), [1, 3]);
      expect(shared.shares.map((part) => part.weight), [0.5, 4.5]);
      expect(planPlacement(model, 256, 2800 * mib, []).missingLayers, 1);
    },
  );
}
