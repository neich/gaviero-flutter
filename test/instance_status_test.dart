// 1.12: the instance directory's optional status digest.
import 'package:flutter_test/flutter_test.dart';
import 'package:gaviero_remote/src/protocol/directory.dart';
import 'package:gaviero_remote/src/services/instance_store.dart';

Map<String, Object?> _instance({Map<String, Object?>? status}) => {
      'instance_id': 'a3f9c2e14b7d8650',
      'workspace': {'id': '4b156f1de41da274', 'display_name': 'gaviero'},
      'url': 'wss://4b156f1de41da274-desk.gaviero.example.com/v1/ws',
      'port': 52093,
      'tui_version': '0.1.0',
      'started_at': '2026-09-09T11:58:03Z',
      'client_connected': false,
      if (status != null) 'status': status,
    };

void main() {
  test('a directory body without status parses (older desktops)', () {
    final info = InstanceInfo.fromJson(_instance());
    expect(info.status, isNull);
    expect(info.toJson().containsKey('status'), isFalse);
  });

  test('a status digest parses, round-trips and picks its chip', () {
    final info = InstanceInfo.fromJson(_instance(status: {
      'working': 1,
      'waiting': 2,
      'review': 0,
      'headline': 'Waiting: permission · Refactor parser',
    }));
    final status = info.status!;
    expect(status.working, 1);
    expect(status.waiting, 2);
    expect(status.headline, 'Waiting: permission · Refactor parser');
    expect(status.label, '2 waiting');
    expect(info.toJson()['status'], {
      'working': 1,
      'waiting': 2,
      'review': 0,
      'headline': 'Waiting: permission · Refactor parser',
    });
    expect(const InstanceStatusDigest(review: 1, working: 3).label, '1 review');
    expect(const InstanceStatusDigest(working: 3).label, '3 working');
    expect(const InstanceStatusDigest().label, 'idle');
    expect(const InstanceStatusDigest().toJson().containsKey('headline'), isFalse);
  });

  test('an instance record keeps the status across a JSON round trip', () {
    const record = InstanceRecord(
      machineHost: 'desk.gaviero.example.com',
      workspaceId: '4b156f1de41da274',
      displayName: 'gaviero',
      url: 'wss://4b156f1de41da274-desk.gaviero.example.com/v1/ws',
      status: InstanceStatusDigest(review: 1, headline: 'Review · Parser'),
    );
    final back = InstanceRecord.fromJson(record.toJson());
    expect(back.status?.review, 1);
    expect(back.status?.headline, 'Review · Parser');
    // A record stored before 1.12 has none.
    final old = InstanceRecord.fromJson({
      'machine_host': 'desk',
      'display_name': 'x',
      'url': 'wss://x/v1/ws',
    });
    expect(old.status, isNull);
  });
}
