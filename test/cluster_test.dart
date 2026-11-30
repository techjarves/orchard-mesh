import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:orchard_mesh/network.dart';
import 'package:orchard_mesh/runtime.dart';
import 'package:orchard_mesh/worker_session.dart';

const model = String.fromEnvironment('SMOKE_GGUF');
const gemmaModel = String.fromEnvironment('GEMMA_SMOKE_GGUF');

void main() {
  test(
    'Gemma 4 generates an answer from a plain message',
    () async {
      final events = await generate((
        model: gemmaModel,
        prompt: 'What is two plus two? Answer with a single digit.',
        bridges: <BridgeConfig>[],
        hostWeight: 1.0,
        context: 256,
        limit: 24,
        threads: 2,
        raw: false,
      )).toList();
      expect(events.whereType<Failed>().map((event) => event.text), isEmpty);
      expect(events.last, isA<Finished>());
      final answer = utf8.decode(
        events.whereType<Token>().expand((event) => event.bytes).toList(),
        allowMalformed: true,
      );
      expect(answer.trim(), isNotEmpty);
    },
    skip: gemmaModel.isEmpty
        ? 'Pass --dart-define=GEMMA_SMOKE_GGUF=/absolute/gemma-4.gguf'
        : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'a worker rejects a modified pairing credential and measures a valid link',
    () async {
      final folder = await Directory.systemTemp.createTemp('orchard-link-');
      final worker = await Worker.start(
        'Test worker',
        'Test backend',
        cache: folder.path,
        advertise: false,
      );
      try {
        expect(worker.code, matches(RegExp(r'^[0-9]{6}$')));
        final wrongNumber = worker.code == '000000' ? '000001' : '000000';
        await expectLater(
          pairWorkerAt(wrongNumber, '127.0.0.1', worker.pairing.port),
          throwsA(isA<FormatException>()),
        );
        final pair = await pairWorkerAt(
          worker.code,
          '127.0.0.1',
          worker.pairing.port,
        );
        final result = await probeLink(pair, '127.0.0.1');
        expect(await workerMemory(pair, '127.0.0.1'), greaterThanOrEqualTo(0));
        expect(result.p95, greaterThanOrEqualTo(result.median));
        final wrongKey = List.filled(64, pair.key[0] == '1' ? '2' : '1').join();
        final wrongToken = Pairing(
          pair.name,
          pair.device,
          pair.port,
          pair.pin,
          wrongKey,
          pair.addresses,
        );
        final wrongCert = Pairing(
          pair.name,
          pair.device,
          pair.port,
          wrongKey,
          pair.key,
          pair.addresses,
        );
        await expectLater(
          probeLink(wrongToken, '127.0.0.1'),
          throwsA(isA<SocketException>()),
        );
        await expectLater(
          probeLink(wrongCert, '127.0.0.1'),
          throwsA(isA<HandshakeException>()),
        );
      } finally {
        await worker.stop();
        await folder.delete(recursive: true);
      }
    },
  );

  test(
    'a real GGUF runs locally and across two paired workers',
    () async {
      final folder = await Directory.systemTemp.createTemp('orchard-cluster-');
      final starts = <Worker>[];
      try {
        final info = await readModelInfo(model);
        expect(info.layers.length, greaterThan(0));
        expect(info.bytes, await File(model).length());
        expect(info.layers.every((bytes) => bytes > 0), isTrue);
        await _infer([]);
        for (var i = 0; i < 2; i++) {
          starts.add(
            await Worker.start(
              'Worker $i',
              computeDevice(),
              cache: '${folder.path}/$i',
              advertise: false,
            ),
          );
        }
        // Run twice to exercise reuse of the full TLS/RPC lifecycle.
        for (var run = 0; run < 2; run++) {
          final bridges = <HostBridge>[];
          var used = 0;
          for (final worker in starts) {
            worker.busy.onChange = () {
              if (worker.busy.value) used++;
            };
          }
          try {
            for (final worker in starts) {
              bridges.add(
                await HostBridge.start(
                  worker.pairing,
                  '127.0.0.1',
                  session: run == 0
                      ? const WorkerSession(
                          host: 'Test host',
                          model: 'Test model',
                          link: 'Local network',
                          layerCount: 2,
                          totalLayers: 6,
                          assignedBytes: 1000,
                          medianMs: 1,
                          p95Ms: 2,
                        )
                      : null,
                ),
              );
            }
            await _infer(
              bridges.map((bridge) => bridge.config(1)).toList(),
              onProcessing: () async {
                if (run == 0) {
                  await Future.wait(
                    bridges.map(
                      (bridge) =>
                          bridge.publishPhase(WorkerPhase.processingPrompt),
                    ),
                  );
                }
              },
            );
            expect(used, 2);
          } finally {
            for (final bridge in bridges) {
              await bridge.close();
            }
          }
          for (final worker in starts) {
            for (
              var attempt = 0;
              worker.busy.value && attempt < 100;
              attempt++
            ) {
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
            expect(worker.busy.value, isFalse);
            expect(worker.activity?.received, greaterThan(0));
            if (run == 0) {
              expect(worker.activity?.session?.host, 'Test host');
              expect(worker.activity?.session?.layerCount, 2);
              expect(worker.activity?.session?.p95Ms, 2);
              expect(worker.activity?.phase, WorkerPhase.processingPrompt);
            } else {
              expect(worker.activity?.session, isNull);
            }
          }
        }
      } finally {
        for (final worker in starts) {
          await worker.stop();
        }
        await folder.delete(recursive: true);
      }
    },
    skip: model.isEmpty
        ? 'Pass --dart-define=SMOKE_GGUF=/absolute/model.gguf'
        : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

Future<void> _infer(
  List<BridgeConfig> bridges, {
  Future<void> Function()? onProcessing,
}) async {
  final events =
      await generate((
        model: model,
        prompt: 'Once upon a time',
        bridges: bridges,
        hostWeight: 1.0,
        context: 256,
        limit: 12,
        threads: 2,
        raw: true,
      )).asyncMap((event) async {
        if (event is Stage && event.text == 'Processing prompt') {
          await onProcessing?.call();
        }
        return event;
      }).toList();
  expect(events.whereType<Failed>().map((event) => event.text), isEmpty);
  expect(events.last, isA<Finished>());
  final output = utf8.decode(
    events.whereType<Token>().expand((chunk) => chunk.bytes).toList(),
    allowMalformed: true,
  );
  expect(output.trim(), isNotEmpty);
}
