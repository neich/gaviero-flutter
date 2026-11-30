/// `GET /v1/instances` body (1.1) — the machine instance directory. Never
/// carries an absolute path or a token; conversation content only in
/// `status.headline` (1.12).
library;

import 'dto.dart';
import 'version.dart';

/// 1.12: an instance's state at a glance — conversation counts and one
/// headline (at most 80 characters, secret-scanned, never a path).
final class InstanceStatusDigest {
  /// Conversations working (streaming, or background agents running).
  final int working;

  /// Conversations waiting for the user: a permission or a question.
  final int waiting;

  /// Turn reviews pending.
  final int review;

  /// The oldest wait or review with its conversation title, else where the
  /// user stands. Null when there is nothing to say.
  final String? headline;

  const InstanceStatusDigest({
    this.working = 0,
    this.waiting = 0,
    this.review = 0,
    this.headline,
  });

  factory InstanceStatusDigest.fromJson(Map<String, Object?> json) =>
      InstanceStatusDigest(
        working: (json['working'] as num?)?.toInt() ?? 0,
        waiting: (json['waiting'] as num?)?.toInt() ?? 0,
        review: (json['review'] as num?)?.toInt() ?? 0,
        headline: json['headline'] as String?,
      );

  Map<String, Object?> toJson() => {
        'working': working,
        'waiting': waiting,
        'review': review,
        if (headline != null) 'headline': headline,
      };

  /// The chip: waiting beats review beats working beats idle.
  String get label => waiting > 0
      ? '$waiting waiting'
      : review > 0
          ? '$review review'
          : working > 0
              ? '$working working'
              : 'idle';
}

final class InstanceInfo {
  final String instanceId;
  final WorkspaceInfo workspace;

  /// `wss://<host>:<port>/v1/ws`
  final String url;
  final int port;
  final String tuiVersion;

  /// RFC 3339.
  final String startedAt;

  /// A mobile client is currently attached; connecting will replace it.
  final bool clientConnected;

  /// 1.9: RFC 3339 time of the instance's latest prompt, permission request
  /// or question, turn review, or turn end. Null from older desktops and
  /// until the first such event since the instance started.
  final String? lastActivityAt;

  /// 1.12: what the instance is doing. Null from older desktops and until
  /// the desktop first reports it.
  final InstanceStatusDigest? status;

  const InstanceInfo({
    required this.instanceId,
    required this.workspace,
    required this.url,
    required this.port,
    required this.tuiVersion,
    required this.startedAt,
    required this.clientConnected,
    this.lastActivityAt,
    this.status,
  });

  factory InstanceInfo.fromJson(Map<String, Object?> json) => InstanceInfo(
        instanceId: json['instance_id'] as String,
        workspace: WorkspaceInfo.fromJson(
            Map<String, Object?>.from(json['workspace'] as Map)),
        url: json['url'] as String,
        port: json['port'] as int,
        tuiVersion: json['tui_version'] as String,
        startedAt: json['started_at'] as String,
        clientConnected: json['client_connected'] as bool,
        lastActivityAt: json['last_activity_at'] as String?,
        status: json['status'] is Map
            ? InstanceStatusDigest.fromJson(
                Map<String, Object?>.from(json['status'] as Map))
            : null,
      );

  Map<String, Object?> toJson() => {
        'instance_id': instanceId,
        'workspace': workspace.toJson(),
        'url': url,
        'port': port,
        'tui_version': tuiVersion,
        'started_at': startedAt,
        'client_connected': clientConnected,
        if (lastActivityAt != null) 'last_activity_at': lastActivityAt,
        if (status != null) 'status': status!.toJson(),
      };
}

/// Only instances with a fresh heartbeat are listed, so "listed" means
/// "running".
final class InstanceDirectory {
  final ProtocolVersion protocolVersion;
  final String host;

  /// RFC 3339.
  final String generatedAt;
  final List<InstanceInfo> instances;

  const InstanceDirectory({
    required this.protocolVersion,
    required this.host,
    required this.generatedAt,
    required this.instances,
  });

  factory InstanceDirectory.fromJson(Map<String, Object?> json) =>
      InstanceDirectory(
        protocolVersion: ProtocolVersion.fromJson(
            Map<String, Object?>.from(json['protocol_version'] as Map)),
        host: json['host'] as String,
        generatedAt: json['generated_at'] as String,
        instances: [
          for (final i in json['instances'] as List)
            InstanceInfo.fromJson(Map<String, Object?>.from(i as Map))
        ],
      );

  Map<String, Object?> toJson() => {
        'protocol_version': protocolVersion.toJson(),
        'host': host,
        'generated_at': generatedAt,
        'instances': [for (final i in instances) i.toJson()],
      };
}
