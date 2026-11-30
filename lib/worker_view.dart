import 'package:flutter/material.dart';

import 'models.dart';
import 'network.dart';
import 'placement.dart';
import 'worker_session.dart';

class WorkerView extends StatelessWidget {
  const WorkerView({
    super.key,
    required this.name,
    required this.worker,
    required this.memory,
    required this.changing,
    required this.technical,
    required this.onRename,
    required this.onToggle,
    required this.onCopy,
  });

  final String name;
  final Worker? worker;
  final int memory;
  final bool changing;
  final bool technical;
  final VoidCallback onRename;
  final VoidCallback onToggle;
  final ValueChanged<String> onCopy;

  @override
  Widget build(BuildContext context) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 780),
      child: _dashboard(context),
    ),
  );

  Widget _dashboard(BuildContext context) {
    final current = worker;
    final busy = current?.busy.value ?? false;
    final activity = current?.activity;
    final active = busy ? activity : null;
    final session = active?.session;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final status = changing
        ? (current == null ? 'Starting worker' : 'Stopping worker')
        : switch (active?.phase) {
            WorkerPhase.connecting => 'Connecting…',
            WorkerPhase.receivingWeights when session != null =>
              technical ? 'Receiving weights' : 'Getting the model ready…',
            WorkerPhase.receivingWeights => 'Connected',
            WorkerPhase.processingPrompt =>
              technical ? 'Processing prompt' : 'Working on the request…',
            WorkerPhase.generating =>
              technical ? 'Running inference' : 'Helping write the answer',
            null => current == null ? 'Worker stopped' : 'Ready to connect',
          };
    final backend = switch (current?.pairing.device) {
      final String name when name.startsWith('MTL') => 'Metal',
      final String name => name,
      _ => null,
    };

    return Card.outlined(
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: BorderSide(color: colors.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ExcludeSemantics(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: colors.primaryContainer,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Icon(
                        Icons.memory,
                        color: colors.onPrimaryContainer,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Worker',
                        style: theme.textTheme.labelLarge?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      Text(name, style: theme.textTheme.headlineSmall),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Edit worker name',
                  onPressed: busy || changing ? null : onRename,
                  icon: const Icon(Icons.edit_outlined),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Semantics(
              liveRegion: true,
              child: Row(
                children: [
                  ExcludeSemantics(
                    child: Icon(
                      Icons.circle,
                      size: 10,
                      color: current == null ? colors.outline : colors.primary,
                    ),
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Text(status, style: theme.textTheme.titleMedium),
                  ),
                ],
              ),
            ),
            if (technical && (backend != null || memory > 0)) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  if (backend != null) Chip(label: Text(backend)),
                  if (memory > 0)
                    Chip(
                      label: Text(
                        '${formatBytes(deviceBudget(memory))} compute budget',
                      ),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 16),
            if (active != null) ...[
              if (technical)
                _ActiveWork(activity: active)
              else if (session != null)
                Text('Helping ${session.host}'),
            ] else if (current != null)
              _PairingCode(
                code: current.code,
                onCopy: () => onCopy(current.code),
              )
            else
              Text(
                'Start Worker to let another device use this one to help run a model.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            if (technical && current != null) ...[
              const SizedBox(height: 12),
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                childrenPadding: const EdgeInsets.only(bottom: 12),
                expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                leading: const Icon(Icons.lan_outlined),
                title: const Text('Connection details'),
                children: [
                  if (session != null) ...[
                    _Detail('Link', session.link),
                    if (session.medianMs != null)
                      _Detail(
                        'Median round trip',
                        '${session.medianMs!.toStringAsFixed(1)} ms',
                      ),
                    if (session.p95Ms != null)
                      _Detail(
                        '95th percentile',
                        '${session.p95Ms!.toStringAsFixed(1)} ms',
                      ),
                  ],
                  if (active != null) _Detail('Host address', active.peer),
                  _Detail('Listening port', '${current.pairing.port}'),
                  for (final route in current.pairing.addresses)
                    _Detail(route.interface, route.address),
                  if (current.pairing.addresses.isEmpty)
                    const Text('No local IPv4 interface detected.'),
                  if (!busy && activity != null)
                    _Detail(
                      'Last session received',
                      formatBytes(activity.received),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.icon(
                onPressed: busy || changing ? null : onToggle,
                icon: Icon(
                  current == null
                      ? Icons.play_arrow_rounded
                      : Icons.stop_rounded,
                ),
                label: Text(current == null ? 'Start worker' : 'Stop worker'),
              ),
            ),
            if (busy) ...[
              const SizedBox(height: 8),
              Text(
                'Stop the run on the other device before stopping this worker.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _PairingCode extends StatelessWidget {
  const _PairingCode({required this.code, required this.onCopy});
  final String code;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return _Surface(
      children: [
        Text('Pairing number', style: theme.textTheme.titleSmall),
        const SizedBox(height: 8),
        SelectableText(
          code,
          style: theme.textTheme.displaySmall?.copyWith(
            letterSpacing: 5,
            fontWeight: FontWeight.w700,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton.icon(
              onPressed: onCopy,
              icon: const Icon(Icons.copy_outlined),
              label: const Text('Copy number'),
            ),
            Text(
              'On the other device, select Host → Add device and enter this number.',
              style: theme.textTheme.bodySmall,
            ),
          ],
        ),
      ],
    );
  }
}

class _ActiveWork extends StatelessWidget {
  const _ActiveWork({required this.activity});
  final WorkerActivity activity;

  @override
  Widget build(BuildContext context) {
    final session = activity.session;
    final theme = Theme.of(context);
    final loading =
        activity.phase == WorkerPhase.receivingWeights && session != null;
    final expected = session?.assignedBytes;
    final received = loading ? activity.receivedDuringLoad : activity.received;
    return _Surface(
      children: [
        Text(
          session?.model ?? 'Active connection',
          style: theme.textTheme.titleLarge,
        ),
        const SizedBox(height: 4),
        Text('Host · ${session?.host ?? activity.peer}'),
        if (session?.layerCount != null) ...[
          const SizedBox(height: 6),
          Text(
            '${session!.layerCount} of ${session.totalLayers} layers assigned',
          ),
        ],
        if (loading || activity.phase == WorkerPhase.connecting) ...[
          const SizedBox(height: 16),
          LinearProgressIndicator(
            semanticsLabel: 'Weight transfer',
            value: loading && expected != null && expected > 0
                ? (received / expected).clamp(0.0, 1.0).toDouble()
                : null,
          ),
          if (loading && expected != null && expected > 0) ...[
            const SizedBox(height: 8),
            Text(
              '${formatBytes(expected)} assigned · cached weights may skip transfer',
              style: theme.textTheme.bodySmall,
            ),
          ],
        ],
        const SizedBox(height: 8),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          runSpacing: 4,
          children: [
            Text('${formatBytes(received)} received'),
            if (activity.bytesPerSecond > 0)
              Text(_transferRate(activity.bytesPerSecond)),
            if (session != null) Text(session.link),
          ],
        ),
      ],
    );
  }
}

class _Surface extends StatelessWidget {
  const _Surface({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainer,
      borderRadius: BorderRadius.circular(16),
    ),
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      ),
    ),
  );
}

class _Detail extends StatelessWidget {
  const _Detail(this.label, this.value);
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 6),
    child: SelectableText('$label · $value'),
  );
}

String _transferRate(double bytesPerSecond) => bytesPerSecond < 1 << 20
    ? '${(bytesPerSecond / 1024).toStringAsFixed(1)} KiB/s'
    : '${formatBytes(bytesPerSecond.round())}/s';
