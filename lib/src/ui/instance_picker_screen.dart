/// Instance picker. One list mixing every paired machine's instances, latest
/// activity first, each row naming its machine; offline rows are
/// greyed and removable. A Machines section below holds the per-machine
/// actions (remove offline instances, forget machine). Pull-to-refresh, tap
/// to connect, long-press to forget. Opened from any section's bar it
/// covers the current instance, which stays connected and is marked here;
/// Back returns to it unchanged. A second tab lists the machines'
/// `gaviero-cli` runs ([CliRunsTab]).
library;

import 'package:flutter/material.dart';

import '../protocol/version.dart';
import '../services/instance_store.dart';
import '../services/notifications.dart';
import '../services/secure_store.dart';
import '../state/hub.dart';
import 'cli_runs_tab.dart';
import 'pairing_screen.dart';
import 'scanner_screen.dart';

/// Picker order across all machines: by the instance's latest event (a
/// prompt sent, a permission request or question, a turn review, or a turn
/// ending — stamped by the desktop, from desktop or phone), most recent
/// first; then instances with no known event by status (in use, reachable,
/// offline). Opening an instance does not move it, and the current one is
/// marked, not pinned. Stable, so store order breaks the remaining ties.
List<InstanceRecord> orderForPicker(
  List<InstanceRecord> instances,
  InstanceStore store,
) {
  int rank(InstanceRecord inst) => switch (store.chipFor(inst)) {
        InstanceChip.inUse => 0,
        InstanceChip.online ||
        InstanceChip.unknown ||
        InstanceChip.needsPairing => 1,
        InstanceChip.offline => 2,
      };

  int compare(InstanceRecord a, InstanceRecord b) {
    final aAt = a.lastActivityAt, bAt = b.lastActivityAt;
    if (aAt != null && bAt != null) return bAt.compareTo(aAt);
    if (aAt != null) return -1;
    if (bAt != null) return 1;
    return rank(a).compareTo(rank(b));
  }

  final indexed = [for (var i = 0; i < instances.length; i++) (i, instances[i])];
  indexed.sort((a, b) {
    final byOrder = compare(a.$2, b.$2);
    return byOrder != 0 ? byOrder : a.$1.compareTo(b.$1);
  });
  return [for (final (_, inst) in indexed) inst];
}

class InstancePickerScreen extends StatefulWidget {
  final RemoteHub controller;

  const InstancePickerScreen({super.key, required this.controller});

  @override
  State<InstancePickerScreen> createState() => _InstancePickerScreenState();
}

class _InstancePickerScreenState extends State<InstancePickerScreen> {
  bool _refreshing = false;

  RemoteHub get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _refresh();
    });
  }

  Future<void> _refresh() async {
    setState(() => _refreshing = true);
    await controller.refreshDirectory();
    if (mounted) setState(() => _refreshing = false);
  }

  Future<void> _scan() async {
    final raw = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (context) => const ScannerScreen()),
    );
    if (raw == null || !mounted) return;
    try {
      final config = parsePairingPayload(
        raw,
        expectedMajor: protocolVersion.major,
      );
      await controller.pair(config);
    } on PairingError catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  Future<void> _forgetInstance(InstanceRecord inst) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Remove this instance from the list?'),
        content: Text(inst.displayName),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed == true) await controller.forgetInstance(inst.key);
  }

  Future<void> _removeOffline(
    MachineRecord machine,
    List<InstanceRecord> offline,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Remove offline instances?'),
        content: Text(
          'Removes ${offline.length} offline instance'
          '${offline.length == 1 ? '' : 's'} on ${machine.host} from the list.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    for (final inst in offline) {
      await controller.forgetInstance(inst.key);
    }
  }

  Future<void> _forgetMachine(MachineRecord machine) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Forget this machine?'),
        content: Text('Removes ${machine.host} and every instance on it.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Forget'),
          ),
        ],
      ),
    );
    if (confirmed == true) await controller.forgetMachine(machine.host);
  }

  Widget _buildList(
    BuildContext context,
    StoreDocument doc,
    InstanceKey? currentKey,
  ) {
    final store = controller.instanceStore;
    bool isOffline(InstanceRecord inst) =>
        inst.key != currentKey && store.chipFor(inst) == InstanceChip.offline;
    final ordered = orderForPicker(doc.instances, store);
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      children: [
        if (_refreshing) const LinearProgressIndicator(minHeight: 2),
        for (final inst in ordered)
          _InstanceRow(
            inst: inst,
            chip: store.chipFor(inst),
            isCurrent: inst.key == currentKey,
            isOffline: isOffline(inst),
            onTap: () => controller.connect(inst),
            onLongPress: () => _forgetInstance(inst),
            onRemove: () => _forgetInstance(inst),
          ),
        if (ordered.isEmpty)
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 16, 16, 12),
            child: Text('No instances yet — pull to refresh, or scan a QR.'),
          ),
        const Divider(),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Text(
            'Machines',
            style: Theme.of(context).textTheme.titleSmall,
          ),
        ),
        for (final machine in doc.machines)
          _MachineTile(
            machine: machine,
            instanceCount: doc.instances
                .where((i) => i.machineHost == machine.host)
                .length,
            offline: [
              for (final i in doc.instances)
                if (i.machineHost == machine.host && isOffline(i)) i,
            ],
            onForgetMachine: () => _forgetMachine(machine),
            onRemoveOffline: (offline) => _removeOffline(machine, offline),
          ),
      ],
    );
  }

  /// One entry per alert channel; each opens Android's page for that
  /// channel, where its sound is chosen.
  Future<void> _showNotificationSounds() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text('Notification sounds'),
              subtitle: Text('Each kind of alert can have its own sound.'),
            ),
            for (final channel in AlertChannel.values)
              ListTile(
                key: Key('channel-${channel.id}'),
                leading: Icon(
                  channel == AlertChannel.waiting
                      ? Icons.front_hand_outlined
                      : Icons.task_alt,
                ),
                title: Text(channel.name),
                subtitle: Text(channel.description),
                trailing: const Icon(Icons.open_in_new),
                onTap: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  Navigator.of(sheetContext).pop();
                  final opened = await controller.relayAlerts
                      .openChannelSettings(channel.id);
                  if (!opened) {
                    messenger.showSnackBar(
                      const SnackBar(
                        content: Text(
                          'Open Android notification settings to change sounds.',
                        ),
                      ),
                    );
                  }
                },
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final doc = controller.instanceStore.doc;
        final hasCurrent = controller.session != null;
        final currentKey = controller.current?.key;
        return PopScope(
          // With an instance behind the picker, Back returns to it.
          canPop: !hasCurrent,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) controller.hideInstances();
          },
          child: DefaultTabController(
          length: 2,
          child: Scaffold(
          appBar: AppBar(
            leading: hasCurrent
                ? BackButton(
                    key: const Key('instances-back'),
                    onPressed: controller.hideInstances,
                  )
                : null,
            title: const Text('Gaviero'),
            bottom: const TabBar(
              tabs: [
                Tab(key: Key('tab-instances'), text: 'Instances'),
                Tab(key: Key('tab-cli-runs'), text: 'CLI runs'),
              ],
            ),
            actions: [
              IconButton(
                key: const Key('notification-sounds'),
                tooltip: 'Notification sounds',
                icon: const Icon(Icons.notifications_outlined),
                onPressed: _showNotificationSounds,
              ),
              IconButton(
                tooltip: 'Pair a machine',
                icon: const Icon(Icons.qr_code_2),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (context) => PairingScreen(controller: controller),
                  ),
                ),
              ),
            ],
          ),
          floatingActionButton: FloatingActionButton(
            tooltip: 'Scan pairing QR',
            onPressed: _scan,
            child: const Icon(Icons.qr_code_scanner),
          ),
          body: TabBarView(
            children: [
              RefreshIndicator(
                onRefresh: _refresh,
                child: doc.machines.isEmpty
                    ? ListView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        children: const [
                          SizedBox(height: 120),
                          Center(child: Text('Pair a machine to get started.')),
                        ],
                      )
                    : _buildList(context, doc, currentKey),
              ),
              doc.machines.isEmpty
                  ? const Center(child: Text('Pair a machine to get started.'))
                  : CliRunsTab(controller: controller),
            ],
          ),
          ),
          ),
        );
      },
    );
  }
}

/// One paired machine in the Machines section, with its actions menu.
class _MachineTile extends StatelessWidget {
  final MachineRecord machine;
  final int instanceCount;

  /// This machine's offline instances (never the current one).
  final List<InstanceRecord> offline;
  final VoidCallback onForgetMachine;
  final void Function(List<InstanceRecord> offline) onRemoveOffline;

  const _MachineTile({
    required this.machine,
    required this.instanceCount,
    required this.offline,
    required this.onForgetMachine,
    required this.onRemoveOffline,
  });

  @override
  Widget build(BuildContext context) {
    return ListTile(
      key: ValueKey('machine-${machine.host}'),
      leading: const Icon(Icons.computer),
      title: Text(machine.host),
      subtitle: Text(
        '$instanceCount instance${instanceCount == 1 ? '' : 's'}',
      ),
      trailing: PopupMenuButton<String>(
        key: ValueKey('machine-menu-${machine.host}'),
        onSelected: (choice) {
          if (choice == 'forget') onForgetMachine();
          if (choice == 'remove-offline') onRemoveOffline(offline);
        },
        itemBuilder: (context) => [
          if (offline.isNotEmpty)
            const PopupMenuItem(
              value: 'remove-offline',
              child: Text('Remove offline instances'),
            ),
          const PopupMenuItem(
            value: 'forget',
            child: Text('Forget machine'),
          ),
        ],
      ),
    );
  }
}

class _InstanceRow extends StatelessWidget {
  final InstanceRecord inst;
  final InstanceChip chip;
  final bool isCurrent;

  /// Offline and not the current instance: greyed, with a remove button.
  final bool isOffline;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback onRemove;

  const _InstanceRow({
    required this.inst,
    required this.chip,
    required this.isCurrent,
    required this.isOffline,
    required this.onTap,
    required this.onLongPress,
    required this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    final id = '${inst.machineHost}-${inst.workspaceId ?? inst.url}';
    final grey = isOffline ? Theme.of(context).disabledColor : null;
    return ListTile(
      key: ValueKey('instance-$id'),
      selected: isCurrent,
      textColor: grey,
      iconColor: grey,
      title: Text(inst.displayName),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Rows from every machine share one list, so each names its own.
          Row(
            key: ValueKey('instance-machine-$id'),
            children: [
              const Icon(Icons.computer, size: 14),
              const SizedBox(width: 4),
              Flexible(
                child: Text(inst.machineHost, overflow: TextOverflow.ellipsis),
              ),
            ],
          ),
          // 1.12: what the instance is doing, while it is online.
          if (inst.status != null && !isOffline) ...[
            Row(
              key: ValueKey('instance-status-$id'),
              children: [
                Icon(
                  inst.status!.waiting > 0
                      ? Icons.warning_amber
                      : inst.status!.review > 0
                          ? Icons.rate_review_outlined
                          : inst.status!.working > 0
                              ? Icons.autorenew
                              : Icons.pause_circle_outline,
                  size: 14,
                  color: inst.status!.waiting > 0
                      ? Colors.amber
                      : inst.status!.review > 0
                          ? Colors.blue
                          : inst.status!.working > 0
                              ? Colors.green
                              : null,
                ),
                const SizedBox(width: 4),
                Text(inst.status!.label),
              ],
            ),
            if (inst.status!.headline != null)
              Text(
                inst.status!.headline!,
                key: ValueKey('instance-headline-$id'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
          ],
          if (inst.lastActivity != null)
            Text(
              'Last activity ${inst.lastActivity}',
              key: ValueKey('instance-activity-$id'),
              style: Theme.of(context).textTheme.labelSmall,
            ),
          if (inst.lastSeen != null)
            Text(
              'Last seen ${inst.lastSeen}',
              style: Theme.of(context).textTheme.labelSmall,
            ),
          if (isCurrent)
            Text(
              'current instance',
              style: Theme.of(context).textTheme.labelSmall,
            ),
          if (chip == InstanceChip.inUse && !isCurrent)
            Text(
              'another device is connected — connecting will replace it',
              style: Theme.of(context).textTheme.labelSmall,
            ),
        ],
      ),
      trailing: isOffline
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _Chip(chip: chip),
                IconButton(
                  key: ValueKey('remove-$id'),
                  tooltip: 'Remove from list',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: onRemove,
                ),
              ],
            )
          : _Chip(chip: chip),
      onTap: onTap,
      onLongPress: onLongPress,
    );
  }
}

class _Chip extends StatelessWidget {
  final InstanceChip chip;
  const _Chip({required this.chip});

  @override
  Widget build(BuildContext context) {
    final (label, color) = switch (chip) {
      InstanceChip.online => ('online', Colors.green),
      InstanceChip.inUse => ('in use', Colors.orange),
      InstanceChip.offline => ('offline', Colors.grey),
      InstanceChip.unknown => ('unknown', Colors.blueGrey),
      InstanceChip.needsPairing => ('needs pairing', Colors.redAccent),
    };
    return Chip(
      label: Text(label),
      labelStyle: chip == InstanceChip.offline
          ? TextStyle(color: Theme.of(context).disabledColor)
          : null,
      visualDensity: VisualDensity.compact,
      side: BorderSide(color: color.withValues(alpha: 0.6)),
    );
  }
}
