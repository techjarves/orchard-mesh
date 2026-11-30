enum WorkerPhase { connecting, receivingWeights, processingPrompt, generating }

class WorkerSession {
  const WorkerSession({
    required this.host,
    required this.model,
    required this.link,
    this.layerCount,
    this.totalLayers,
    this.assignedBytes,
    this.medianMs,
    this.p95Ms,
  });

  final String host;
  final String model;
  final String link;
  final int? layerCount;
  final int? totalLayers;
  final int? assignedBytes;
  final double? medianMs;
  final double? p95Ms;

  Map<String, Object?> toMessage() => {
    'host': host,
    'model': model,
    'link': link,
    'layers': layerCount,
    'totalLayers': totalLayers,
    'bytes': assignedBytes,
    'median': medianMs,
    'p95': p95Ms,
  };

  factory WorkerSession.fromMessage(Map<String, dynamic> message) {
    String label(String key, int max) {
      final value = message[key];
      if (value is! String ||
          value.trim().isEmpty ||
          value.length > max ||
          value.contains(RegExp(r'[\x00-\x1f]'))) {
        throw const FormatException('Invalid worker session label.');
      }
      return value;
    }

    int? count(String key, int max) {
      final value = message[key];
      if (value == null) return null;
      if (value is! int || value < 0 || value > max) {
        throw const FormatException('Invalid worker session count.');
      }
      return value;
    }

    double? latency(String key) {
      final value = message[key];
      if (value == null) return null;
      if (value is! num || !value.isFinite || value < 0 || value > 60000) {
        throw const FormatException('Invalid worker session latency.');
      }
      return value.toDouble();
    }

    final layers = count('layers', 1024);
    final total = count('totalLayers', 1024);
    if ((layers == null) != (total == null) ||
        (layers != null && layers > total!)) {
      throw const FormatException('Invalid worker layer assignment.');
    }
    return WorkerSession(
      host: label('host', 80),
      model: label('model', 255),
      link: label('link', 32),
      layerCount: layers,
      totalLayers: total,
      assignedBytes: count('bytes', 1 << 45),
      medianMs: latency('median'),
      p95Ms: latency('p95'),
    );
  }
}

class WorkerActivity {
  WorkerActivity({
    required this.sessionId,
    required this.peer,
    required this.session,
  });

  final String? sessionId;
  final String peer;
  final WorkerSession? session;
  WorkerPhase phase = WorkerPhase.connecting;
  int received = 0;
  int receivedDuringLoad = 0;
  double bytesPerSecond = 0;

  void receive(int bytes) {
    received += bytes;
    if (phase == WorkerPhase.receivingWeights) receivedDuringLoad += bytes;
  }
}
