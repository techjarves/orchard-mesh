import "dart:typed_data";

import 'runtime.dart';

const _mib = 1 << 20;

typedef PlacementWorker = ({String id, int memory, double latency});
typedef PlacementShare = ({String? id, int layers, int bytes, double weight});

class Placement {
  const Placement(this.shares, this.missingLayers);
  final List<PlacementShare> shares;
  final int missingLayers;
  bool get fits => missingLayers == 0;
}

int deviceBudget(int available) => available * 9 ~/ 10;

Placement planPlacement(
  ModelInfo model,
  int context,
  int availableHostMemory,
  List<PlacementWorker> workers,
) {
  final roundedContext = (context + 255) ~/ 256 * 256;
  final cache = model.kvBytesPerTokenPerLayer * roundedContext;
  final costs = model.layers.map((bytes) => bytes + cache).toList();
  final total = costs.length;
  final fixed =
      model.fixedBytes +
      model.vocabulary * (context < 256 ? context : 256) * 4 +
      640 * _mib;
  final hostBudget = deviceBudget(availableHostMemory);
  var hostFrom = total;
  var hostBytes = fixed;
  while (hostFrom > 0 && hostBytes + costs[hostFrom - 1] <= hostBudget) {
    hostFrom--;
    hostBytes += costs[hostFrom];
  }
  if (fixed > hostBudget) return Placement([], total);

  if (hostFrom == 0) {
    return Placement([
      (id: null, layers: total, bytes: hostBytes, weight: 1),
    ], 0);
  }

  final nearby = workers.toList()
    ..sort((a, b) => a.latency.compareTo(b.latency));
  final shares = <PlacementShare>[];
  var next = 0;
  for (final worker in nearby) {
    var bytes = 350 * _mib;
    final budget = deviceBudget(worker.memory);
    final start = next;
    while (next < hostFrom && bytes + costs[next] <= budget) {
      bytes += costs[next];
      next++;
    }
    if (next == start) continue;
    final count = next - start;
    // llama.cpp divides layer indexes by (layer count + output). Put each
    // boundary between indexes to keep float rounding away from a layer.
    shares.add((
      id: worker.id,
      layers: count,
      bytes: bytes,
      weight: count - (shares.isEmpty ? 0.5 : 0),
    ));
    if (next == hostFrom) break;
  }
  shares.add((
    id: null,
    layers: total - hostFrom,
    bytes: hostBytes,
    weight: total - hostFrom + (shares.isEmpty ? 1 : 1.5),
  ));
  return Placement(shares, hostFrom - next);
}

// Mirror the pinned llama.cpp layer split, including its F32 boundaries
// and final output layer on the host. We only count repeating layers here.
List<({int layers, int? bytes})> describeLayerSplit(
  ModelInfo model,
  List<double> weights,
) {
  final splits = Float32List.fromList(weights);
  for (var i = 1; i < splits.length; i++) {
    splits[i] += splits[i - 1];
  }
  final total = splits.last;
  for (var i = 0; i < splits.length; i++) {
    splits[i] /= total;
  }
  final counts = List.filled(weights.length, 0);
  final bytes = List.filled(weights.length, 0);
  final ratio = Float32List(1);
  var device = 0;
  for (var index = 0; index < model.layers.length; index++) {
    ratio[0] = index / (model.layers.length + 1);
    while (device < splits.length - 1 && ratio[0] >= splits[device]) {
      device++;
    }
    counts[device]++;
    bytes[device] += model.layers[index];
  }
  return [
    for (var i = 0; i < weights.length; i++)
      (
        layers: counts[i],
        bytes: model.shards < 2 && model.layers.every((size) => size > 0)
            ? bytes[i]
            : null,
      ),
  ];
}
