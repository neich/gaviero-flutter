/// Directory refresh before reconnecting, and notification targets.
library;

import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gaviero_remote/src/services/directory_client.dart';
import 'package:gaviero_remote/src/services/instance_store.dart';
import 'package:gaviero_remote/src/services/kv.dart';
import 'package:gaviero_remote/src/state/hub.dart';
import 'package:gaviero_remote/src/transport/connection.dart';

import 'every_tab_test.dart' show CapturingSocket;
import 'support/relay_machine.dart';

void main() {
  test(
    'onAppResumed reconnects when the directory reports a new url',
    () async {
      final store = InstanceStore(kv: MemoryKv());
      store.doc = StoreDocument(
        machines: const [
          MachineRecord(
            host: 'alpha',
            token: 't',
            directoryUrl: 'https://ws-alpha/v1/instances',
            pairedAt: 'x',
            tlsCa: testTlsCa,
            relayHost: testRelayHost,
            relaySecret: testRelaySecret,
          ),
        ],
        instances: const [
          InstanceRecord(
            machineHost: 'alpha',
            workspaceId: 'ws',
            displayName: 'gaviero',
            url: 'wss://ws1-alpha/v1/ws',
          ),
        ],
      );
      var fetches = 0;
      final connected = <Uri>[];
      final controller = RemoteHub(
        instanceStore: store,
        directoryClient: DirectoryClient(
          fetch: (url, token) async {
            fetches++;
            return DirectoryFetchResult(
              200,
              jsonEncode({
                'protocol_version': {'major': 1, 'minor': 1},
                'host': 'alpha',
                'generated_at': '2026-09-09T15:31:04Z',
                'instances': [
                  {
                    'instance_id': 'i',
                    'workspace': {'id': 'ws', 'display_name': 'gaviero'},
                    'url': 'wss://ws2-alpha/v1/ws',
                    'port': 2,
                    'tui_version': '0.1.0',
                    'started_at': '2026-09-09T15:31:04Z',
                    'client_connected': false,
                  },
                ],
              }),
            );
          },
        ),
        connectionFactory: () => RemoteConnection(
          connector: (url, token) async {
            connected.add(url);
            throw StateError('offline');
          },
        ),
      );
      await controller.connect(store.doc.instances.single);
      await controller.session!.connection.stop();
      connected.clear();
      await controller.onAppResumed();
      expect(fetches, 1);
      expect(connected, [Uri.parse('wss://ws2-alpha/v1/ws')]);
      await controller.session!.connection.stop();
    },
  );

  test('openNotificationTarget shows the picker over an unknown instance',
      () async {
    final store = InstanceStore(kv: MemoryKv());
    store.doc = StoreDocument(
      machines: const [
        MachineRecord(
          host: 'alpha',
          token: 't',
          directoryUrl: 'https://ws-alpha/v1/instances',
          pairedAt: 'x',
          tlsCa: testTlsCa,
          relayHost: testRelayHost,
          relaySecret: testRelaySecret,
        ),
      ],
      instances: const [
        InstanceRecord(
          machineHost: 'alpha',
          workspaceId: 'ws',
          displayName: 'gaviero',
          url: 'wss://ws1-alpha/v1/ws',
        ),
      ],
    );
    final controller = RemoteHub(
      instanceStore: store,
      directoryClient: DirectoryClient(
        fetch: (url, token) async => const DirectoryFetchResult(404, ''),
      ),
      connectionFactory: () => RemoteConnection(
        connector: (url, token) async {
          throw StateError('offline');
        },
      ),
    );
    await controller.connect(store.doc.instances.single);
    await controller.session!.connection.stop();
    expect(controller.current, isNotNull);
    await controller.openNotificationTarget(
      machineHost: 'other.gaviero.example.com',
      workspaceId: 'nope',
      convId: 'c1',
    );
    // The current session is kept behind the picker.
    expect(controller.showingInstances, isTrue);
    expect(controller.current?.workspaceId, 'ws');
  });

  group('background', () {
    void hello(CapturingSocket socket) => socket.serverSend({
          'version': {'major': 1, 'minor': 0},
          'instance_id': 'i1',
          'seq': 1,
          'revision': 1,
          'type': 'hello',
          'payload': {
            'protocol_version': {'major': 1, 'minor': 0},
            'instance_id': 'i1',
            'tui_version': '0.1.0',
            'workspace': {'id': 'ws', 'display_name': 'gaviero'},
            'capabilities': <String>[],
            'confirm_required': <String>[],
            'allowed_slash_commands': <String>[],
            'limits': {
              'max_frame_bytes': 262144,
              'max_prompt_bytes': 131072,
              'command_rate_per_second': 10,
            },
          },
        });

    (RemoteHub, List<CapturingSocket>) hub() {
      final store = InstanceStore(kv: MemoryKv())
        ..doc = const StoreDocument(
          machines: [
            MachineRecord(
              host: 'alpha',
              token: 't',
              pairedAt: 'x',
              tlsCa: testTlsCa,
              relayHost: testRelayHost,
              relaySecret: testRelaySecret,
            ),
          ],
          instances: [
            InstanceRecord(
              machineHost: 'alpha',
              workspaceId: 'ws',
              displayName: 'gaviero',
              url: 'wss://ws-alpha/v1/ws',
            ),
          ],
        );
      final sockets = <CapturingSocket>[];
      final hub = RemoteHub(
        instanceStore: store,
        directoryClient: DirectoryClient(
          fetch: (url, token) async => const DirectoryFetchResult(404, ''),
        ),
        connectionFactory: () => RemoteConnection(
          connector: (url, token) async {
            sockets.add(CapturingSocket());
            return sockets.last;
          },
        ),
      );
      return (hub, sockets);
    }

    test('the socket closes after the grace period and reopens on resume', () {
      fakeAsync((async) {
        final (controller, sockets) = hub();
        controller.connect(controller.instanceStore.doc.instances.single);
        async.flushMicrotasks();
        hello(sockets.single);
        async.flushMicrotasks();
        final connection = controller.session!.connection;
        expect(connection.phase, ConnectionPhase.connected);

        controller.onAppPaused();
        async.elapse(RemoteHub.backgroundGrace);
        expect(connection.phase, ConnectionPhase.offline);
        async.elapse(const Duration(hours: 1));
        expect(sockets, hasLength(1));

        controller.onAppResumed();
        async.flushMicrotasks();
        expect(sockets, hasLength(2));
      });
    });

    test('a quick switch to another app keeps the socket', () {
      fakeAsync((async) {
        final (controller, sockets) = hub();
        controller.connect(controller.instanceStore.doc.instances.single);
        async.flushMicrotasks();
        hello(sockets.single);
        controller.onAppPaused();
        async.elapse(RemoteHub.backgroundGrace ~/ 2);
        controller.onAppResumed();
        async.elapse(const Duration(minutes: 5));
        expect(
          controller.session!.connection.phase,
          ConnectionPhase.connected,
        );
        expect(sockets, hasLength(1));
      });
    });

    test('connecting while already in the background does not stay open', () {
      fakeAsync((async) {
        final (controller, sockets) = hub();
        controller.onAppPaused();
        async.elapse(RemoteHub.backgroundGrace);
        controller.connect(controller.instanceStore.doc.instances.single);
        async.elapse(const Duration(hours: 1));
        expect(controller.session!.connection.phase, ConnectionPhase.offline);
        expect(sockets, hasLength(1));
      });
    });
  });
}
