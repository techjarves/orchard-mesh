import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'models.dart';
import 'models_view.dart';
import 'network.dart';
import 'placement.dart';
import 'runtime.dart';
import 'worker_identity.dart';
import 'worker_session.dart';
import 'worker_view.dart';

void main() => runApp(const OrchardMeshApp());

class OrchardMeshApp extends StatelessWidget {
  const OrchardMeshApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Orchard Mesh',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: _theme(Brightness.light),
      darkTheme: _theme(Brightness.dark),
      home: const ClusterScreen(),
    );
  }
}

ThemeData _theme(Brightness brightness) {
  final scheme = ColorScheme.fromSeed(
    seedColor: const Color(0xff25724e),
    brightness: brightness,
  );
  return ThemeData(
    colorScheme: scheme,
    inputDecorationTheme: const InputDecorationTheme(
      border: OutlineInputBorder(),
      floatingLabelBehavior: FloatingLabelBehavior.always,
    ),
    expansionTileTheme: const ExpansionTileThemeData(
      shape: RoundedRectangleBorder(),
      collapsedShape: RoundedRectangleBorder(),
    ),
    visualDensity: VisualDensity.standard,
    materialTapTargetSize: MaterialTapTargetSize.padded,
  );
}

class _Peer {
  _Peer(this.pairing);
  final Pairing pairing;
  final weight = TextEditingController(text: '1');
  final extraRoutes = <RouteAddress>[];
  final results = <String, LinkResult>{};
  String? selected;
  bool testing = false;
  int availableMemory = 0;
  bool active = true;
  String? error;

  List<RouteAddress> get routes => [...pairing.addresses, ...extraRoutes];
}

class ClusterScreen extends StatefulWidget {
  const ClusterScreen({super.key});

  @override
  State<ClusterScreen> createState() => _ClusterScreenState();
}

class _ClusterScreenState extends State<ClusterScreen> {
  final _prompt = TextEditingController();
  final _context = TextEditingController(text: '2048');
  final _limit = TextEditingController(text: '128');
  final _hostWeight = TextEditingController(text: '2');
  final _outputScroll = ScrollController();
  final _outputPanelKey = GlobalKey();
  final _peers = <_Peer>[];
  final _models = ModelLibrary();
  Worker? _worker;
  String? _model;
  ModelInfo? _modelInfo;
  int _hostMemory = 0;
  int _workerMemory = 0;
  String _workerName = 'This device';
  bool _readingModel = false;
  bool _autoPlacement = true;
  String? _error;
  bool _workerRole = false;
  bool _working = false;
  bool _stopRequested = false;
  bool _changingWorker = false;
  bool _pairing = false;
  bool _raw = false;
  bool _technical = false;
  String _output = '';
  String? _stage;
  double? _firstToken;
  double? _tokenRate;
  int _tokens = 0;
  Duration _elapsed = Duration.zero;
  Timer? _runClock;
  String? _hostBackend;
  Map<String?, int>? _runningLayers;

  bool get _busy => _working || _pairing || _changingWorker || _worker != null;

  @override
  void initState() {
    super.initState();
    unawaited(_models.initialize());
    unawaited(_loadWorkerName());
    try {
      _hostBackend = computeDevice();
    } catch (_) {
      // The runtime may be unavailable, for example in widget tests.
    }
  }

  @override
  void dispose() {
    _runClock?.cancel();
    _models.dispose();
    _prompt.dispose();
    _context.dispose();
    _limit.dispose();
    _hostWeight.dispose();
    _outputScroll.dispose();
    for (final peer in _peers) {
      peer.weight.dispose();
    }
    final worker = _worker;
    if (worker != null) {
      worker.onActivity = null;
      unawaited(worker.stop());
    }
    super.dispose();
  }

  Future<void> _keepAwake(bool enable) async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await WakelockPlus.toggle(enable: enable);
      } catch (_) {
        // The foreground session can still run if wake lock is unavailable.
      }
    }
  }

  Future<void> _pickModel() async {
    try {
      final result = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['gguf'],
      );
      if (!mounted || _busy || result == null) return;
      final path = result.files.single.path;
      if (path == null || !await File(path).exists()) {
        throw const FileSystemException('Could not access the GGUF file.');
      }
      if (mounted && !_busy) await _selectModel(path);
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    }
  }

  Future<void> _openModels() async {
    final chosen = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => FractionallySizedBox(
        heightFactor: 0.82,
        child: ModelsView(library: _models, technical: _technical),
      ),
    );
    if (mounted && !_busy && chosen != null) await _selectModel(chosen);
  }

  Future<void> _selectModel(String path) async {
    setState(() {
      _model = path;
      _modelInfo = null;
      _readingModel = true;
      _error = null;
    });
    ModelInfo? info;
    var available = 0;
    try {
      info = await readModelInfo(path);
      available = await Isolate.run(availableComputeMemory);
    } catch (_) {
      // A model the inspector cannot describe can still be placed manually.
    }
    if (!mounted || _model != path) return;
    setState(() {
      _modelInfo = info;
      _hostMemory = available;
      _readingModel = false;
    });
  }

  Placement? _placement() {
    final model = _modelInfo;
    final context = int.tryParse(_context.text.trim());
    if (model == null ||
        !model.canPlan ||
        _hostMemory <= 0 ||
        context == null ||
        context < 256 ||
        context > 32768) {
      return null;
    }
    return planPlacement(model, context, _hostMemory, [
      for (final peer in _peers)
        if (peer.active &&
            !peer.testing &&
            peer.availableMemory > 0 &&
            peer.results[peer.selected] != null)
          (
            id: peer.pairing.pin,
            memory: peer.availableMemory,
            latency: peer.results[peer.selected]!.p95,
          ),
    ]);
  }

  Future<void> _addWorker() async {
    final code = await _ask(
      title: 'Add a device',
      label: 'Six-digit pairing code',
      description:
          'On the other device, open Orchard Mesh, select Worker, and tap Start worker. Enter the code shown there.',
      action: 'Connect',
      numericCode: true,
    );
    if (!mounted || _busy || code == null) return;
    setState(() {
      _pairing = true;
      _error = null;
    });
    try {
      final peer = await findWorker(
        code,
        pairedPins: _peers.map((worker) => worker.pairing.pin).toSet(),
      );
      if (!mounted) return;
      if (_peers.any((existing) => existing.pairing.pin == peer.pin)) {
        throw const FormatException('This worker is already paired.');
      }
      final entry = _Peer(peer);
      setState(() {
        _peers.add(entry);
        _error = null;
      });
      if (entry.routes.isNotEmpty) await _testRoutes(entry);
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _pairing = false);
    }
  }

  Future<void> _testRoutes(_Peer peer) async {
    if (peer.testing) return;
    setState(() {
      peer.testing = true;
      peer.error = null;
    });
    final results = await Future.wait(
      peer.routes.map((route) async {
        try {
          final measured = await probeLink(peer.pairing, route.address);
          return (route.address, measured);
        } catch (_) {
          return (route.address, null);
        }
      }),
    );
    final reachable = {
      for (final (address, result) in results) address: ?result,
    };
    final sorted = reachable.keys.toList()
      ..sort((a, b) => reachable[a]!.p95.compareTo(reachable[b]!.p95));
    final selected = sorted.firstOrNull;
    var memory = 0;
    if (selected != null) {
      try {
        memory = await workerMemory(peer.pairing, selected);
      } catch (_) {
        // Older workers can contribute with manual weights.
      }
    }
    if (!mounted || !_peers.contains(peer)) return;
    setState(() {
      peer.results
        ..clear()
        ..addAll(reachable);
      peer.selected = selected;
      peer.availableMemory = memory;
      peer.error = selected == null
          ? 'No advertised route replied. Check the network and local-network permissions, or add an IPv4 address.'
          : null;
      peer.testing = false;
    });
  }

  Future<void> _addRoute(_Peer peer) async {
    final value = await _ask(
      title: 'Add an IP route',
      label: 'Worker IPv4 address',
      description:
          'Use the address shown on the worker for your Wi-Fi, Ethernet or USB network.',
      action: 'Test route',
    );
    if (!mounted || _busy || value == null || !_peers.contains(peer)) return;
    try {
      final address = parseAddress(value);
      setState(() {
        if (!peer.routes.any((route) => route.address == address)) {
          peer.extraRoutes.add((address: address, interface: 'Manual'));
        }
        peer.selected = address;
      });
      await _testRoutes(peer);
    } catch (error) {
      setState(() => peer.error = _message(error));
    }
  }

  Future<void> _loadWorkerName() async {
    final label = await defaultDeviceLabel();
    String? saved;
    try {
      saved = await readWorkerLabel();
    } catch (_) {
      // The default is available when the settings location is unavailable.
    }
    if (mounted && _workerName == 'This device') {
      setState(
        () => _workerName = _cleanLabel(saved ?? label, 'This device', 64),
      );
    }
  }

  Future<void> _renameWorker() async {
    final name = await _ask(
      title: 'Worker name',
      label: 'Device name',
      description: 'The host sees this name when pairing.',
      action: 'Save',
      initial: _workerName,
    );
    if (!mounted || name == null) return;
    if (name.isEmpty ||
        name.length > 64 ||
        name.contains(RegExp(r'[\x00-\x1f]'))) {
      setState(() => _error = 'Enter a name with 1–64 characters.');
      return;
    }
    try {
      await saveWorkerLabel(name);
      if (mounted) {
        setState(() {
          _workerName = name;
          _worker?.pairing.name = name;
          _error = null;
        });
      }
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    }
  }

  Future<void> _toggleWorker() async {
    setState(() {
      _changingWorker = true;
      _error = null;
    });
    try {
      final worker = _worker;
      if (worker != null) {
        worker.onActivity = null;
        await worker.stop();
        await _keepAwake(false);
        if (mounted) {
          setState(() {
            _worker = null;
            _workerMemory = 0;
          });
        }
      } else {
        final started = await Worker.start(
          _workerName,
          await Isolate.run(computeDevice),
        );
        if (!mounted) {
          await started.stop();
          return;
        }
        started.onActivity = () {
          if (mounted) setState(() {});
        };
        setState(() => _worker = started);
        final memory = await Isolate.run(availableComputeMemory);
        if (mounted && _worker == started) {
          setState(() => _workerMemory = memory);
        }
        await _keepAwake(true);
      }
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _changingWorker = false);
    }
  }

  Future<String?> _ask({
    required String title,
    required String label,
    required String description,
    required String action,
    bool numericCode = false,
    String initial = '',
  }) => showDialog<String>(
    context: context,
    builder: (context) => _InputDialog(
      title: title,
      label: label,
      description: description,
      action: action,
      numericCode: numericCode,
      initial: initial,
    ),
  );

  double _weight(TextEditingController controller) {
    final value = double.tryParse(controller.text);
    if (value == null || !value.isFinite || value < 0.1 || value > 100) {
      throw const FormatException('Enter a layer weight between 0.1 and 100.');
    }
    return value;
  }

  List<_Peer> _participants(Placement? automatic) => automatic == null
      ? _peers.where((peer) => peer.active).toList()
      : [
          for (final share in automatic.shares)
            if (share.id != null)
              _peers.firstWhere((peer) => peer.pairing.pin == share.id),
        ];

  List<double> _runWeights(Placement? automatic, List<_Peer> workers) =>
      automatic != null && automatic.fits
      ? automatic.shares.map((share) => share.weight).toList()
      : [
          ...workers.map((peer) => _weight(peer.weight)),
          workers.isEmpty ? 1 : _weight(_hostWeight),
        ];

  String? _runIssue(Placement? automatic, List<_Peer> workers) {
    if (_model == null) return 'Choose a model to get started.';
    if (_readingModel) return 'Checking the model…';
    final context = int.tryParse(_context.text.trim()) ?? 0;
    final limit = int.tryParse(_limit.text.trim()) ?? 0;
    if (context < 256 || context > 32768 || limit < 1 || limit >= context) {
      return _technical
          ? 'Set context to 256–32768 and output below context in Model settings.'
          : 'Open Technical details to fix the model settings.';
    }
    if (automatic != null && !automatic.fits) {
      return 'This model may need more memory. Add a device or choose a smaller model.';
    }
    for (final peer in workers) {
      if (peer.testing) {
        return 'Checking the connection to ${peer.pairing.name}…';
      }
      if (peer.selected == null) {
        return 'Open ${peer.pairing.name} and tap Check connection.';
      }
    }
    try {
      _runWeights(automatic, workers);
    } on FormatException catch (error) {
      return _technical
          ? error.message
          : 'Open Technical details to fix the device settings.';
    }
    final prompt = _prompt.text.trim();
    if (prompt.isEmpty) return 'Type a message to run the model.';
    if (prompt.contains('\u0000') || prompt.length > 100000) {
      return 'Shorten your message or remove unsupported characters.';
    }
    return null;
  }

  Future<void> _run() async {
    if (_busy) return;
    final automatic = _autoPlacement ? _placement() : null;
    final hosts = _participants(automatic);
    if (_runIssue(automatic, hosts) != null) return;
    final openBridges = <HostBridge>[];
    final model = _model!;
    final prompt = _prompt.text.trim();
    final maxContext = int.parse(_context.text.trim());
    final limit = int.parse(_limit.text.trim());
    final weights = _runWeights(automatic, hosts);
    final info = _modelInfo;
    final assignments = info == null ? null : describeLayerSplit(info, weights);
    final started = Stopwatch()..start();
    var firstSample = 0;
    var sentGenerating = false;
    final buffer = StringBuffer();
    final decoder = const Utf8Decoder(
      allowMalformed: true,
    ).startChunkedConversion(StringConversionSink.fromStringSink(buffer));
    setState(() {
      _error = null;
      _working = true;
      _stopRequested = false;
      _stage = hosts.isEmpty
          ? 'Starting local inference'
          : 'Connecting to workers';
      _output = '';
      _firstToken = null;
      _tokenRate = null;
      _tokens = 0;
      _elapsed = Duration.zero;
      _runningLayers = assignments == null
          ? const {}
          : {
              for (final (index, peer) in hosts.indexed)
                peer.pairing.pin: assignments[index].layers,
              null: assignments.last.layers,
            };
    });
    _runClock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _elapsed = started.elapsed);
    });
    await _keepAwake(true);
    try {
      final configs = <BridgeConfig>[];
      final localWeight = weights.last;
      for (final (index, peer) in hosts.indexed) {
        final assignment = assignments?[index];
        final route = peer.selected!;
        final measured = peer.results[route];
        final bridge = await HostBridge.start(
          peer.pairing,
          route,
          session: WorkerSession(
            host: _cleanLabel(_workerName, 'Host', 80),
            model: _cleanLabel(
              model.split(Platform.pathSeparator).last,
              'GGUF model',
              200,
            ),
            layerCount: assignment?.layers,
            totalLayers: info?.layers.length,
            assignedBytes: assignment?.bytes,
            link: _linkLabel(peer, route),
            medianMs: measured?.median,
            p95Ms: measured?.p95,
          ),
        );
        openBridges.add(bridge);
        configs.add(bridge.config(weights[index]));
      }
      if (_stopRequested) {
        if (mounted) setState(() => _stage = 'Stopped');
        return;
      }
      await for (final event in generate((
        model: model,
        prompt: prompt,
        bridges: configs,
        hostWeight: localWeight,
        context: maxContext,
        limit: limit,
        raw: _raw,
        threads: hostThreads(Platform.numberOfProcessors),
      ))) {
        if (!mounted) {
          cancelGeneration();
          continue;
        }
        switch (event) {
          case Token(:final bytes):
            final followOutput =
                !_outputScroll.hasClients ||
                _outputScroll.position.extentAfter < 24;
            if (!sentGenerating) {
              sentGenerating = true;
              for (final bridge in openBridges) {
                unawaited(bridge.publishPhase(WorkerPhase.generating));
              }
            }
            decoder.add(bytes);
            final time = started.elapsedMicroseconds;
            setState(() {
              _output = buffer.toString();
              _tokens++;
              if (_tokens == 1) {
                firstSample = time;
                _firstToken = time / Duration.microsecondsPerSecond;
              } else if (time > firstSample) {
                _tokenRate =
                    (_tokens - 1) *
                    Duration.microsecondsPerSecond /
                    (time - firstSample);
              }
              if (!_stopRequested) _stage = 'Generating';
            });
            if (followOutput) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted && _outputScroll.hasClients) {
                  _outputScroll.jumpTo(_outputScroll.position.maxScrollExtent);
                }
              });
            }
          case Stage(:final text):
            if (text == 'Processing prompt') {
              for (final bridge in openBridges) {
                unawaited(bridge.publishPhase(WorkerPhase.processingPrompt));
              }
            }
            if (!_stopRequested) setState(() => _stage = text);
          case Failed(:final text):
            setState(() {
              _error = text;
              _stage = 'Run failed';
            });
          case Finished(:final cancelled):
            setState(() => _stage = cancelled ? 'Stopped' : 'Complete');
        }
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = _message(error);
          _stage = 'Run failed';
        });
      }
    } finally {
      started.stop();
      _runClock?.cancel();
      decoder.close();
      for (final bridge in openBridges) {
        await bridge.close();
      }
      await _keepAwake(false);
      if (mounted) {
        setState(() {
          _working = false;
          _runningLayers = null;
          _elapsed = started.elapsed;
          _output = buffer.toString();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final plan = _workerRole ? null : _placement();
    final automatic = _autoPlacement ? plan : null;
    final participants = _participants(automatic);
    final issue = _workerRole || _working
        ? null
        : _runIssue(automatic, participants);
    return Scaffold(
      bottomNavigationBar: _workerRole
          ? null
          : _runBar(issue, participants.length),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, viewport) {
            final wide = viewport.maxWidth >= 1000;
            final pad = viewport.maxWidth >= 650 ? 32.0 : 16.0;
            return ListView(
              padding: EdgeInsets.fromLTRB(pad, 24, pad, 32),
              children: [
                Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1280),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            DecoratedBox(
                              decoration: BoxDecoration(
                                color: colors.primaryContainer,
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.all(12),
                                child: Icon(
                                  Icons.hub_outlined,
                                  color: colors.onPrimaryContainer,
                                ),
                              ),
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Text(
                                'Orchard Mesh',
                                style: theme.textTheme.headlineMedium?.copyWith(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 20),
                        Wrap(
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 12,
                          runSpacing: 8,
                          children: [
                            SegmentedButton<bool>(
                              segments: const [
                                ButtonSegment(
                                  value: false,
                                  label: Text('Host'),
                                  icon: Icon(Icons.computer),
                                ),
                                ButtonSegment(
                                  value: true,
                                  label: Text('Worker'),
                                  icon: Icon(Icons.memory),
                                ),
                              ],
                              selected: {_workerRole},
                              onSelectionChanged: _busy
                                  ? null
                                  : (value) {
                                      setState(() {
                                        _workerRole = value.single;
                                        _error = null;
                                      });
                                    },
                            ),
                            FilterChip(
                              selected: _technical,
                              showCheckmark: false,
                              onSelected: (show) =>
                                  setState(() => _technical = show),
                              label: const Text('Technical details'),
                              avatar: Icon(
                                _technical ? Icons.check : Icons.tune,
                                size: 18,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 20),
                        if (_error case final error?)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 16),
                            child: Semantics(
                              liveRegion: true,
                              child: Material(
                                color: colors.errorContainer,
                                borderRadius: BorderRadius.circular(14),
                                child: Padding(
                                  padding: const EdgeInsets.all(16),
                                  child: Text(
                                    _displayError(error),
                                    style: TextStyle(
                                      color: colors.onErrorContainer,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        if (_workerRole)
                          _workerPanel()
                        else ...[
                          _modelPanel(),
                          const SizedBox(height: 16),
                          if (wide)
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  flex: 5,
                                  child: _cluster(automatic, participants),
                                ),
                                const SizedBox(width: 20),
                                Expanded(flex: 6, child: _inference()),
                              ],
                            )
                          else ...[
                            _cluster(automatic, participants),
                            const SizedBox(height: 16),
                            _inference(),
                          ],
                          if (_technical) ...[
                            const SizedBox(height: 16),
                            _advanced(plan),
                          ],
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _modelPanel() => _Panel(
    title: 'Model',
    icon: Icons.inventory_2_outlined,
    children: [
      Text(
        _model?.split(Platform.pathSeparator).last ??
            'Choose a model file or find one in the library.',
        style: Theme.of(context).textTheme.titleMedium,
      ),
      if (_readingModel)
        const Padding(
          padding: EdgeInsets.only(top: 8),
          child: LinearProgressIndicator(semanticsLabel: 'Checking the model'),
        )
      else if (_technical)
        if (_modelInfo case final info?)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              '${formatBytes(info.bytes)} · ${info.layers.length} layers · ${info.architecture}',
            ),
          ),
      const SizedBox(height: 12),
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          OutlinedButton.icon(
            onPressed: _busy ? null : _pickModel,
            icon: const Icon(Icons.file_open_outlined),
            label: const Text('Choose model file'),
          ),
          OutlinedButton.icon(
            onPressed: _busy ? null : _openModels,
            icon: const Icon(Icons.library_books_outlined),
            label: const Text('Model library'),
          ),
        ],
      ),
    ],
  );

  Widget _cluster(Placement? automatic, List<_Peer> workers) {
    final colors = Theme.of(context).colorScheme;
    final layers = <String?, int>{};
    final info = _modelInfo;
    if (_technical) {
      if (_runningLayers case final running?) {
        layers.addAll(running);
      } else if (automatic != null && !automatic.fits) {
        layers.addEntries(
          automatic.shares.map((share) => MapEntry(share.id, share.layers)),
        );
      } else if (info != null) {
        try {
          final split = describeLayerSplit(
            info,
            _runWeights(automatic, workers),
          );
          for (final (index, peer) in workers.indexed) {
            layers[peer.pairing.pin] = split[index].layers;
          }
          layers[null] = split.last.layers;
        } on FormatException {
          // The run bar reports which settings need attention.
        }
      }
    }
    final missing = _working || !_technical ? 0 : automatic?.missingLayers ?? 0;
    final summary = [
      ('Host', layers[null] ?? 0, colors.primary),
      for (final (index, peer) in _peers.indexed)
        (
          peer.pairing.name,
          layers[peer.pairing.pin] ?? 0,
          _workerColor(colors, index),
        ),
      if (missing > 0) ('Unplaced', missing, colors.error),
    ].where((part) => part.$2 > 0).toList();

    return _Panel(
      title: 'Devices',
      icon: Icons.devices_other,
      children: [
        if (summary.isNotEmpty) ...[
          Text(
            _working ? 'Run layer split' : 'Planned layer split',
            style: Theme.of(context).textTheme.labelLarge,
          ),
          const SizedBox(height: 8),
          Semantics(
            label: summary
                .map((part) => '${part.$1}: ${part.$2} layers')
                .join(', '),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(5),
              child: SizedBox(
                height: 9,
                child: Row(
                  children: [
                    for (final (_, count, color) in summary)
                      Expanded(
                        flex: count,
                        child: ColoredBox(color: color),
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (missing > 0)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '$missing layers unplaced',
                style: TextStyle(color: colors.error),
              ),
            ),
          const SizedBox(height: 14),
        ],
        _deviceRow(
          icon: Icons.computer_outlined,
          name: _workerName,
          color: colors.primary,
          details: [
            'This device runs the model',
            if (_technical && _hostBackend != null)
              _backendLabel(_hostBackend!),
            if (_technical && _hostMemory > 0)
              '${formatBytes(deviceBudget(_hostMemory))} budget',
          ],
          layers: layers[null],
        ),
        for (final (index, peer) in _peers.indexed) ...[
          const Divider(height: 20),
          _peerPanel(
            peer,
            color: _workerColor(colors, index),
            layers: layers.isEmpty && missing == 0
                ? null
                : layers[peer.pairing.pin] ?? 0,
            manual: automatic == null,
            selectedForRun: _runningLayers != null && _runningLayers!.isNotEmpty
                ? (_runningLayers![peer.pairing.pin] ?? 0) > 0
                : workers.contains(peer),
          ),
        ],
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            onPressed: _busy || _peers.length >= 8 ? null : _addWorker,
            icon: const Icon(Icons.add_link),
            label: Text(_pairing ? 'Looking for device…' : 'Add device'),
          ),
        ),
      ],
    );
  }

  Color _workerColor(ColorScheme colors, int index) =>
      [colors.tertiary, colors.secondary, colors.outline][index % 3];

  Widget _deviceRow({
    required IconData icon,
    required String name,
    required Color color,
    required List<String> details,
    int? layers,
  }) {
    final theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ExcludeSemantics(child: Icon(icon, color: color, size: 20)),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(name, style: theme.textTheme.titleSmall),
              const SizedBox(height: 3),
              Text(
                details.join(' · '),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              if (layers != null)
                Text(
                  '$layers ${layers == 1 ? 'layer' : 'layers'}',
                  style: theme.textTheme.labelLarge,
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _advanced(Placement? plan) => Card.outlined(
    margin: EdgeInsets.zero,
    clipBehavior: Clip.antiAlias,
    child: ExpansionTile(
      leading: const Icon(Icons.tune),
      title: const Text('Model settings'),
      childrenPadding: const EdgeInsets.all(16),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            _number(_context, 'Context tokens'),
            _number(_limit, 'Max output tokens'),
            if (_peers.isNotEmpty && (!_autoPlacement || plan == null))
              _number(_hostWeight, 'Host layer weight', decimal: true),
          ],
        ),
        if (_model != null && !_readingModel)
          SwitchListTile(
            title: const Text('Automatic placement'),
            subtitle: Text(
              plan == null
                  ? 'A memory estimate is unavailable for this setup.'
                  : 'Assign layers using estimated device memory and measured latency.',
            ),
            contentPadding: EdgeInsets.zero,
            value: _autoPlacement && plan != null,
            onChanged: _busy || plan == null
                ? null
                : (value) => setState(() => _autoPlacement = value),
          ),
        SwitchListTile(
          title: const Text('Raw prompt'),
          subtitle: const Text('Skip the model’s chat template.'),
          contentPadding: EdgeInsets.zero,
          value: _raw,
          onChanged: _busy ? null : (value) => setState(() => _raw = value),
        ),
      ],
    ),
  );

  Widget _number(
    TextEditingController controller,
    String label, {
    bool decimal = false,
  }) => SizedBox(
    width: 150,
    child: TextField(
      controller: controller,
      onChanged: (_) => setState(() {}),
      enabled: !_busy,
      keyboardType: TextInputType.numberWithOptions(decimal: decimal),
      decoration: InputDecoration(labelText: label),
    ),
  );

  Widget _peerPanel(
    _Peer peer, {
    required Color color,
    required int? layers,
    required bool manual,
    required bool selectedForRun,
  }) {
    final route = peer.selected;
    final result = peer.results[route];
    final link = route == null ? null : _linkLabel(peer, route);
    final status = !peer.active
        ? 'Paused'
        : peer.testing
        ? 'Checking connection…'
        : route == null
        ? 'Check connection'
        : !selectedForRun || layers == 0
        ? 'On standby'
        : _working && (_stage == 'Processing prompt' || _stage == 'Generating')
        ? 'Helping'
        : 'Ready';
    return ExpansionTile(
      key: ObjectKey(peer),
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      title: _deviceRow(
        icon: _workerIcon(peer.pairing),
        name: peer.pairing.name,
        color: color,
        details: [
          status,
          if (link != null &&
              (_technical || link == 'Wi-Fi' || link == 'Ethernet'))
            link,
          if (_technical) ...[
            _backendLabel(peer.pairing.device),
            if (!peer.testing && result != null)
              '${result.p95.toStringAsFixed(1)} ms p95',
          ],
        ],
        layers: layers,
      ),
      children: [
        SwitchListTile(
          title: const Text('Use this device'),
          contentPadding: EdgeInsets.zero,
          value: peer.active,
          onChanged: _busy
              ? null
              : (active) => setState(() => peer.active = active),
        ),
        if (_technical) ...[
          if (peer.availableMemory > 0)
            Text(
              '${formatBytes(deviceBudget(peer.availableMemory))} estimated compute budget',
            ),
          if (peer.active && manual)
            _number(peer.weight, 'Layer weight', decimal: true),
          for (final route in peer.routes)
            if (peer.results[route.address] case final result?)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '${route.address} · ${route.interface} · ${result.median.toStringAsFixed(1)} ms median · ${result.p95.toStringAsFixed(1)} ms p95',
                ),
              ),
          if (peer.results.isNotEmpty) ...[
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              key: ValueKey((peer.pairing.pin, route)),
              isExpanded: true,
              initialValue: route,
              decoration: const InputDecoration(labelText: 'Connection route'),
              items: [
                for (final address in peer.results.keys)
                  DropdownMenuItem(value: address, child: Text(address)),
              ],
              onChanged: _busy || peer.testing
                  ? null
                  : (value) => setState(() => peer.selected = value),
            ),
          ],
        ],
        if (peer.error case final error?)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              _technical
                  ? error
                  : 'Couldn’t reach this device. Keep Orchard Mesh open on both devices, then check the connection again.',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            OutlinedButton(
              onPressed: _busy || peer.testing ? null : () => _testRoutes(peer),
              child: Text(peer.testing ? 'Checking…' : 'Check connection'),
            ),
            if (_technical)
              TextButton(
                onPressed: _busy || peer.testing ? null : () => _addRoute(peer),
                child: const Text('Add IP address'),
              ),
            TextButton(
              onPressed: _busy
                  ? null
                  : () {
                      setState(() => _peers.remove(peer));
                      peer.weight.dispose();
                    },
              child: const Text('Remove device'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _runBar(String? issue, int workers) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final status = _working
        ? _displayStage
        : _pairing
        ? 'Connecting to device…'
        : issue ??
              (workers == 0
                  ? 'Ready on this device'
                  : 'Ready with $workers helping ${workers == 1 ? 'device' : 'devices'}');
    final action = FilledButton.icon(
      onPressed: _working
          ? (_stopRequested
                ? null
                : () {
                    setState(() {
                      _stopRequested = true;
                      _stage = 'Stopping';
                    });
                    cancelGeneration();
                  })
          : _busy || issue != null
          ? null
          : () {
              FocusScope.of(context).unfocus();
              final output = _outputPanelKey.currentContext;
              if (output != null && MediaQuery.sizeOf(context).width < 1000) {
                unawaited(
                  Scrollable.ensureVisible(
                    output,
                    duration: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : const Duration(milliseconds: 240),
                  ),
                );
              }
              unawaited(_run());
            },
      icon: Icon(_working ? Icons.stop : Icons.play_arrow),
      label: Text(_working ? 'Stop run' : 'Run model'),
    );
    final statusText = Semantics(
      liveRegion: true,
      child: Text(
        status,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: issue != null ? colors.onSurfaceVariant : colors.onSurface,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
    return Material(
      color: colors.surfaceContainer,
      child: SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Center(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1280),
            child: LayoutBuilder(
              builder: (context, viewport) {
                final narrow =
                    viewport.maxWidth < 330 ||
                    MediaQuery.textScalerOf(context).scale(14) > 21;
                return narrow
                    ? Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [statusText, action],
                      )
                    : Row(
                        children: [
                          Expanded(child: statusText),
                          const SizedBox(width: 12),
                          action,
                        ],
                      );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _inference() => _Panel(
    key: _outputPanelKey,
    title: 'Ask the model',
    icon: Icons.bolt_outlined,
    children: [
      TextField(
        controller: _prompt,
        onChanged: (_) => setState(() {}),
        enabled: !_working,
        minLines: 3,
        maxLines: 6,
        decoration: const InputDecoration(
          labelText: 'Your message',
          hintText: 'What would you like to ask?',
        ),
      ),
      const SizedBox(height: 16),
      if (!_working)
        if (_stage != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Semantics(liveRegion: true, child: Text(_displayStage)),
          ),
      if (_technical && _stage != null) ...[
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _metric(
              'Elapsed',
              '${(_elapsed.inMilliseconds / 1000).toStringAsFixed(1)} s',
            ),
            _metric(
              'First token',
              _firstToken == null
                  ? '—'
                  : '${_firstToken!.toStringAsFixed(2)} s',
            ),
            _metric('Tokens/s', _tokenRate?.toStringAsFixed(1) ?? '—'),
            _metric('Tokens', '$_tokens'),
          ],
        ),
        const SizedBox(height: 12),
      ],
      if (_working && _firstToken == null) ...[
        const LinearProgressIndicator(semanticsLabel: 'Preparing the answer'),
        const SizedBox(height: 12),
      ],
      if (_output.isNotEmpty) ...[
        Row(
          children: [
            Expanded(
              child: Text(
                'Answer',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            IconButton(
              tooltip: 'Copy output',
              onPressed: () => _copy(_output, 'Output copied'),
              icon: const Icon(Icons.copy_outlined),
            ),
          ],
        ),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 400),
          child: Scrollbar(
            controller: _outputScroll,
            child: SingleChildScrollView(
              controller: _outputScroll,
              child: Align(
                alignment: Alignment.topLeft,
                child: SelectableText(
                  _output,
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
              ),
            ),
          ),
        ),
      ],
    ],
  );

  Widget _metric(String label, String value) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: theme.textTheme.labelMedium),
            Text(value, style: theme.textTheme.titleMedium),
          ],
        ),
      ),
    );
  }

  Widget _workerPanel() => WorkerView(
    name: _workerName,
    worker: _worker,
    memory: _workerMemory,
    changing: _changingWorker,
    technical: _technical,
    onRename: _renameWorker,
    onToggle: _toggleWorker,
    onCopy: (code) => _copy(code, 'Pairing number copied'),
  );

  String get _displayStage {
    final stage = _stage ?? 'Starting…';
    if (_technical) return stage;
    if (stage.startsWith('Loading model weights')) {
      return stage.replaceFirst('Loading model weights', 'Loading model');
    }
    return switch (stage) {
      'Starting local inference' => 'Starting on this device…',
      'Connecting to workers' => 'Connecting to devices…',
      'Processing prompt' => 'Reading your message…',
      'Generating' => 'Writing an answer…',
      'Complete' => 'Done',
      'Run failed' => 'Couldn’t finish',
      _ => stage,
    };
  }

  String _displayError(String error) {
    if (_technical) return error;
    if (error.contains('unsupported chat template')) {
      return 'This model needs a custom message format. Try another model or see Raw prompt in Technical details.';
    }
    if (error.contains('exceed') && error.contains('context')) {
      return 'Your message is too long for this model. Try a shorter message.';
    }
    if (error.startsWith('SocketException') ||
        error.startsWith('HandshakeException') ||
        error.startsWith('Could not connect to worker')) {
      return 'Couldn’t connect. Keep Orchard Mesh open on both devices and check they’re on the same network.';
    }
    return error;
  }

  Future<void> _copy(String value, String confirmation) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(confirmation)));
    }
  }
}

String _cleanLabel(String value, String fallback, int limit) {
  final clean = value.replaceAll(RegExp(r'[\x00-\x1f]'), ' ').trim();
  if (clean.isEmpty) return fallback;
  if (clean.length <= limit) return clean;
  final lastUnit = clean.codeUnitAt(limit - 1);
  return clean.substring(0, (lastUnit & 0xfc00) == 0xd800 ? limit - 1 : limit);
}

String _backendLabel(String device) =>
    device.startsWith('MTL') ? 'Metal' : device;

IconData _workerIcon(Pairing pairing) {
  final name = pairing.name.trim().toLowerCase();
  return switch (pairing.platform) {
    'android' when name.startsWith('pixel tablet') => Icons.tablet_android,
    'android' when name.startsWith('pixel ') => Icons.phone_android,
    'android' => Icons.android,
    'ios' when name.startsWith('ipad') => Icons.tablet_mac,
    'ios' when name.startsWith('iphone') => Icons.phone_iphone,
    'macos' || 'windows' || 'linux' => Icons.computer_outlined,
    _ => Icons.devices_outlined,
  };
}

String _linkLabel(_Peer peer, String address) {
  if (address.startsWith('127.')) return 'Forwarded link';
  final interface = peer.routes
      .where((route) => route.address == address)
      .firstOrNull
      ?.interface;
  if (interface != null &&
      (interface.startsWith('wlan') ||
          (interface == 'en0' && peer.pairing.platform == 'ios'))) {
    return 'Wi-Fi';
  }
  if (interface?.startsWith('eth') == true) return 'Ethernet';
  return 'Local network';
}

String _message(Object error) {
  return switch (error) {
    FormatException(:final message) => message,
    SocketException(:final message) => message,
    _ => error.toString(),
  };
}

class _Panel extends StatelessWidget {
  const _Panel({
    super.key,
    required this.title,
    required this.icon,
    required this.children,
  });
  final String title;
  final IconData icon;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(icon, color: theme.colorScheme.primary),
                const SizedBox(width: 10),
                Expanded(child: Text(title, style: theme.textTheme.titleLarge)),
              ],
            ),
            const SizedBox(height: 14),
            ...children,
          ],
        ),
      ),
    );
  }
}

class _InputDialog extends StatefulWidget {
  const _InputDialog({
    required this.title,
    required this.label,
    required this.description,
    required this.action,
    required this.numericCode,
    required this.initial,
  });
  final String title;
  final String label;
  final String description;
  final String action;
  final bool numericCode;
  final String initial;

  @override
  State<_InputDialog> createState() => _InputDialogState();
}

class _InputDialogState extends State<_InputDialog> {
  late final _input = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  bool get _canSubmit => !widget.numericCode || _input.text.length == 6;

  void _done() => Navigator.pop(context, _input.text.trim());

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(widget.title),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(widget.description),
        const SizedBox(height: 16),
        TextField(
          autofocus: true,
          controller: _input,
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: widget.numericCode
              ? TextInputType.number
              : TextInputType.text,
          inputFormatters: widget.numericCode
              ? [
                  FilteringTextInputFormatter.digitsOnly,
                  LengthLimitingTextInputFormatter(6),
                ]
              : null,
          onChanged: widget.numericCode ? (_) => setState(() {}) : null,
          decoration: InputDecoration(labelText: widget.label),
          onSubmitted: (_) {
            if (_canSubmit) _done();
          },
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: _canSubmit ? _done : null,
        child: Text(widget.action),
      ),
    ],
  );
}
