/// Machine + instance pairing document (Plan D §3.1). One JSON string under
/// `instances_v2`. Every machine is reached through gaviero-relay; a stored
/// machine without relay data is dropped on load (it cannot be reached).
library;

import 'dart:convert';

import '../protocol/directory.dart';
import 'kv.dart';

const instancesV2Key = 'instances_v2';

final class MachineRecord {
  final String host;
  final String token;
  final String? directoryUrl;
  final String pairedAt;

  /// Token is dead (401 / 4001 / 4006); user must pair again.
  final bool needsPairing;

  /// The machine's private CA (base64 DER) from the QR `tls_ca`. Only this
  /// CA is trusted for the machine.
  final String tlsCa;

  /// Dial this host (`host[:port]`, default 443) for every connection to
  /// the machine, naming the instance by SNI.
  final String relayHost;

  /// Bearer secret for the relay's notification stream.
  final String relaySecret;

  const MachineRecord({
    required this.host,
    required this.token,
    this.directoryUrl,
    required this.pairedAt,
    this.needsPairing = false,
    required this.tlsCa,
    required this.relayHost,
    required this.relaySecret,
  });

  MachineRecord copyWith({
    String? token,
    String? directoryUrl,
    String? pairedAt,
    bool? needsPairing,
  }) =>
      MachineRecord(
        host: host,
        token: token ?? this.token,
        directoryUrl: directoryUrl ?? this.directoryUrl,
        pairedAt: pairedAt ?? this.pairedAt,
        needsPairing: needsPairing ?? this.needsPairing,
        tlsCa: tlsCa,
        relayHost: relayHost,
        relaySecret: relaySecret,
      );

  Map<String, Object?> toJson() => {
        'host': host,
        'token': token,
        if (directoryUrl != null) 'directory_url': directoryUrl,
        'paired_at': pairedAt,
        'needs_pairing': needsPairing,
        'tls_ca': tlsCa,
        'relay_host': relayHost,
        'relay_secret': relaySecret,
      };

  /// Null for a record without relay data — it cannot be reached.
  static MachineRecord? tryFromJson(Map<String, Object?> json) {
    final tlsCa = json['tls_ca'], relayHost = json['relay_host'];
    final relaySecret = json['relay_secret'];
    if (tlsCa is! String || relayHost is! String || relaySecret is! String) {
      return null;
    }
    return MachineRecord(
      host: json['host'] as String,
      token: json['token'] as String,
      directoryUrl: json['directory_url'] as String?,
      pairedAt: json['paired_at'] as String? ?? '',
      needsPairing: json['needs_pairing'] as bool? ?? false,
      tlsCa: tlsCa,
      relayHost: relayHost,
      relaySecret: relaySecret,
    );
  }
}

final class InstanceRecord {
  final String machineHost;
  final String? workspaceId;
  final String displayName;
  final String url;
  final String? lastSeen;
  final bool lastOnline;
  final bool inUse;

  /// Last probe returned 404 — a 1.0 desktop, still connectable.
  final bool lastUnknown;

  /// When this device last opened the instance (UTC ISO-8601); null if it
  /// never has.
  final String? lastUsed;

  /// The instance's latest event the directory reported (RFC 3339): a prompt
  /// sent, a permission request or question, a turn review, or a turn end.
  /// Orders the picker, most recent first. Kept across desktop restarts.
  final String? lastActivity;

  /// 1.12: the instance's state as its directory last reported it (counts
  /// and a headline). Shown only while the instance is online.
  final InstanceStatusDigest? status;

  const InstanceRecord({
    required this.machineHost,
    this.workspaceId,
    required this.displayName,
    required this.url,
    this.lastSeen,
    this.lastOnline = false,
    this.inUse = false,
    this.lastUnknown = false,
    this.lastUsed,
    this.lastActivity,
    this.status,
  });

  InstanceKey get key => InstanceKey(machineHost, workspaceId);

  /// [lastUsed] parsed; null when never used or unparseable.
  DateTime? get lastUsedAt =>
      lastUsed == null ? null : DateTime.tryParse(lastUsed!);

  /// [lastActivity] parsed; null when unknown or unparseable.
  DateTime? get lastActivityAt =>
      lastActivity == null ? null : DateTime.tryParse(lastActivity!);

  InstanceRecord copyWith({
    String? workspaceId,
    String? displayName,
    String? url,
    String? lastSeen,
    bool? lastOnline,
    bool? inUse,
    bool? lastUnknown,
    String? lastUsed,
    String? lastActivity,
    InstanceStatusDigest? status,
  }) =>
      InstanceRecord(
        machineHost: machineHost,
        workspaceId: workspaceId ?? this.workspaceId,
        displayName: displayName ?? this.displayName,
        url: url ?? this.url,
        lastSeen: lastSeen ?? this.lastSeen,
        lastOnline: lastOnline ?? this.lastOnline,
        inUse: inUse ?? this.inUse,
        lastUnknown: lastUnknown ?? this.lastUnknown,
        lastUsed: lastUsed ?? this.lastUsed,
        lastActivity: lastActivity ?? this.lastActivity,
        status: status ?? this.status,
      );

  Map<String, Object?> toJson() => {
        'machine_host': machineHost,
        if (workspaceId != null) 'workspace_id': workspaceId,
        'display_name': displayName,
        'url': url,
        if (lastSeen != null) 'last_seen': lastSeen,
        'last_online': lastOnline,
        'in_use': inUse,
        'last_unknown': lastUnknown,
        if (lastUsed != null) 'last_used': lastUsed,
        if (lastActivity != null) 'last_activity': lastActivity,
        if (status != null) 'status': status!.toJson(),
      };

  factory InstanceRecord.fromJson(Map<String, Object?> json) => InstanceRecord(
        machineHost: json['machine_host'] as String,
        workspaceId: json['workspace_id'] as String?,
        displayName: json['display_name'] as String,
        url: json['url'] as String,
        lastSeen: json['last_seen'] as String?,
        lastOnline: json['last_online'] as bool? ?? false,
        inUse: json['in_use'] as bool? ?? false,
        lastUnknown: json['last_unknown'] as bool? ?? false,
        lastUsed: json['last_used'] as String?,
        lastActivity: json['last_activity'] as String?,
        status: json['status'] is Map
            ? InstanceStatusDigest.fromJson(
                Map<String, Object?>.from(json['status'] as Map))
            : null,
      );
}

final class InstanceKey {
  final String machineHost;
  final String? workspaceId;
  const InstanceKey(this.machineHost, this.workspaceId);

  @override
  bool operator ==(Object other) =>
      other is InstanceKey &&
      other.machineHost == machineHost &&
      other.workspaceId == workspaceId;

  @override
  int get hashCode => Object.hash(machineHost, workspaceId);
}

enum InstanceChip { online, inUse, offline, unknown, needsPairing }

final class StoreDocument {
  final int v;
  final List<MachineRecord> machines;
  final List<InstanceRecord> instances;
  final InstanceKey? lastInstance;

  const StoreDocument({
    this.v = 2,
    this.machines = const [],
    this.instances = const [],
    this.lastInstance,
  });

  StoreDocument copyWith({
    List<MachineRecord>? machines,
    List<InstanceRecord>? instances,
    InstanceKey? lastInstance,
    bool clearLast = false,
  }) =>
      StoreDocument(
        v: v,
        machines: machines ?? this.machines,
        instances: instances ?? this.instances,
        lastInstance: clearLast ? null : (lastInstance ?? this.lastInstance),
      );

  Map<String, Object?> toJson() => {
        'v': v,
        'machines': [for (final m in machines) m.toJson()],
        'instances': [for (final i in instances) i.toJson()],
        if (lastInstance != null)
          'last_instance': {
            'machine_host': lastInstance!.machineHost,
            'workspace_id': lastInstance!.workspaceId,
          },
      };

  factory StoreDocument.fromJson(Map<String, Object?> json) {
    InstanceKey? last;
    final rawLast = json['last_instance'];
    if (rawLast is Map) {
      final lastMap = Map<String, Object?>.from(rawLast);
      last = InstanceKey(
        lastMap['machine_host'] as String,
        lastMap['workspace_id'] as String?,
      );
    }
    final machines = [
      for (final m in json['machines'] as List? ?? const [])
        ?MachineRecord.tryFromJson(Map<String, Object?>.from(m as Map))
    ];
    final hosts = {for (final m in machines) m.host};
    return StoreDocument(
      v: json['v'] as int? ?? 2,
      machines: machines,
      instances: [
        for (final i in json['instances'] as List? ?? const [])
          if (InstanceRecord.fromJson(Map<String, Object?>.from(i as Map))
              case final inst when hosts.contains(inst.machineHost))
            inst
      ],
      lastInstance:
          last != null && hosts.contains(last.machineHost) ? last : null,
    );
  }
}

final class InstanceStore {
  final KvStore kv;
  StoreDocument doc = const StoreDocument();

  InstanceStore({KvStore? kv}) : kv = kv ?? const SecureKv();

  Future<void> load() async {
    final raw = await kv.read(instancesV2Key);
    if (raw != null) {
      try {
        doc = StoreDocument.fromJson(
            Map<String, Object?>.from(jsonDecode(raw) as Map));
      } on Object {
        doc = const StoreDocument();
      }
    }
  }

  Future<void> persist() async {
    await kv.write(instancesV2Key, jsonEncode(doc.toJson()));
  }

  MachineRecord? machine(String host) {
    for (final m in doc.machines) {
      if (m.host == host) return m;
    }
    return null;
  }

  InstanceRecord? instance(InstanceKey key) {
    for (final i in doc.instances) {
      if (i.key == key) return i;
    }
    return null;
  }

  Future<void> upsertMachine(MachineRecord record) async {
    final machines = [...doc.machines];
    final idx = machines.indexWhere((m) => m.host == record.host);
    if (idx >= 0) {
      machines[idx] = record;
    } else {
      machines.add(record);
    }
    doc = doc.copyWith(machines: machines);
    await persist();
  }

  Future<void> upsertInstance(InstanceRecord record) async {
    final instances = [...doc.instances];
    final idx = instances.indexWhere((i) {
      if (i.machineHost != record.machineHost) return false;
      if (record.workspaceId != null && i.workspaceId != null) {
        return i.workspaceId == record.workspaceId;
      }
      return i.url == record.url;
    });
    if (idx >= 0) {
      final prev = instances[idx];
      instances[idx] = prev.copyWith(
        workspaceId: record.workspaceId ?? prev.workspaceId,
        displayName: record.displayName,
        url: record.url,
        lastSeen: record.lastSeen ?? prev.lastSeen,
        lastOnline: record.lastOnline,
        inUse: record.inUse,
        lastUnknown: record.lastUnknown,
        lastUsed: record.lastUsed ?? prev.lastUsed,
        lastActivity: _later(record, prev)?.lastActivity,
        status: record.status,
      );
    } else {
      instances.add(record);
    }
    doc = doc.copyWith(instances: instances);
    await persist();
  }

  /// Whichever of [a] / [b] has the later [InstanceRecord.lastActivity]; a
  /// restarted desktop reports none until its next event, so the stored one
  /// is kept.
  static InstanceRecord? _later(InstanceRecord a, InstanceRecord b) {
    final at = a.lastActivityAt, bt = b.lastActivityAt;
    if (at == null) return bt == null ? null : b;
    if (bt == null) return a;
    return at.isAfter(bt) ? a : b;
  }

  Future<void> setLastInstance(InstanceKey key) async {
    doc = doc.copyWith(lastInstance: key);
    await persist();
  }

  /// The user opened [key]: stamp its [InstanceRecord.lastUsed] and make it
  /// the instance reconnected at startup, in one write.
  Future<void> markUsed(InstanceKey key, {DateTime? at}) async {
    final stamp = (at ?? DateTime.now()).toUtc().toIso8601String();
    doc = doc.copyWith(
      instances: [
        for (final i in doc.instances)
          i.key == key ? i.copyWith(lastUsed: stamp) : i
      ],
      lastInstance: key,
    );
    await persist();
  }

  Future<void> forgetInstance(InstanceKey key) async {
    doc = doc.copyWith(
      instances: [
        for (final i in doc.instances)
          if (i.key != key) i
      ],
      clearLast: doc.lastInstance == key,
    );
    await persist();
  }

  Future<void> forgetMachine(String host) async {
    doc = doc.copyWith(
      machines: [
        for (final m in doc.machines)
          if (m.host != host) m
      ],
      instances: [
        for (final i in doc.instances)
          if (i.machineHost != host) i
      ],
      clearLast: doc.lastInstance?.machineHost == host,
    );
    await persist();
  }

  Future<void> markMachineNeedsPairing(String host) async {
    final m = machine(host);
    if (m == null) return;
    await upsertMachine(m.copyWith(needsPairing: true));
  }

  InstanceChip chipFor(InstanceRecord inst) {
    final m = machine(inst.machineHost);
    if (m != null && m.needsPairing) return InstanceChip.needsPairing;
    if (inst.lastUnknown) return InstanceChip.unknown;
    if (!inst.lastOnline) return InstanceChip.offline;
    if (inst.inUse) return InstanceChip.inUse;
    return InstanceChip.online;
  }
}
