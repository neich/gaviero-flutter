/// B8 verification (machine-verifiable part): the chip row is built from
/// `hello.allowed_slash_commands` (a command not in the allow-list is
/// absent entirely), confirm-gated commands raise a dialog and send
/// `confirmed: true`, argument-taking chips prefill, and
/// `slash_not_allowed` renders as a calm inline notice. `@` completion asks
/// only a `file_completions` server, drops stale replies, and inserts
/// `@<path> ` on tap.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gaviero_remote/src/state/app_state.dart';
import 'package:gaviero_remote/src/state/controller.dart';
import 'package:gaviero_remote/src/transport/connection.dart';
import 'package:gaviero_remote/src/transport/socket.dart';
import 'package:gaviero_remote/src/ui/composer.dart';

import 'support/relay_machine.dart';

final class CapturingSocket implements WsSocket {
  final _controller = StreamController<dynamic>();
  final sent = <Map<String, Object?>>[];

  @override
  int? closeCode;
  @override
  String? closeReason;

  @override
  Stream<dynamic> get frames => _controller.stream;

  @override
  void send(String text) => sent.add(jsonDecode(text) as Map<String, Object?>);

  @override
  Future<void> close([int? code, String? reason]) async {
    if (!_controller.isClosed) await _controller.close();
  }

  void serverSend(Map<String, Object?> envelope) =>
      _controller.add(jsonEncode(envelope));
}

int _seq = 1;

Future<(RemoteController, CapturingSocket)> connectedController({
  List<String> capabilities = const [],
}) async {
  _seq = 1;
  final socket = CapturingSocket();
  final controller = RemoteController(
    connection: RemoteConnection(connector: (url, token) async => socket),
    state: AppState(),
  );
  await controller.connection.start(Uri.parse('wss://h/v1/ws'), 't',
      tlsCa: testTlsCa, relayHost: testRelayHost);
  socket.serverSend({
    'version': {'major': 1, 'minor': 0},
    'instance_id': 'i1',
    'seq': _seq++,
    'revision': 1,
    'type': 'hello',
    'payload': {
      'protocol_version': {'major': 1, 'minor': 0},
      'instance_id': 'i1',
      'tui_version': '0.1.0',
      'workspace': {'id': 'w', 'display_name': 'w'},
      'capabilities': capabilities,
      'confirm_required': ['/reset', '/autoapprove'],
      // Deliberately NOT the full desktop set: /run and /compact are absent.
      'allowed_slash_commands': ['/model', '/reset', '/lite'],
      'limits': {
        'max_frame_bytes': 262144,
        'max_prompt_bytes': 131072,
        'command_rate_per_second': 10,
      },
    },
  });
  socket.serverSend({
    'version': {'major': 1, 'minor': 0},
    'instance_id': 'i1',
    'seq': _seq++,
    'revision': 1,
    'type': 'conversation_state_changed',
    'payload': {
      'conversation': {
        'conv_id': 'c1',
        'conv_revision': 1,
        'title': 'Chat',
        'is_streaming': false,
        'auto_approve': false,
      },
      'active_id': 'c1',
    },
  });
  await Future<void>.delayed(Duration.zero);
  return (controller, socket);
}

/// Mirrors the production host ([ChatScreen]'s `ListenableBuilder`): the
/// composer rebuilds when the controller or the mirror state changes, which is
/// how a tab switch reaches it.
Widget host(RemoteController controller) => MaterialApp(
      home: Scaffold(
        body: ListenableBuilder(
          listenable: controller,
          builder: (context, _) => Composer(controller: controller),
        ),
      ),
    );

/// One summary-only frame, the way the TUI projects a streaming transition on
/// a conversation that is not the desktop-active tab.
Future<void> conversationState(
  WidgetTester tester,
  CapturingSocket socket, {
  required String convId,
  required bool isStreaming,
  String activeId = 'c1',
}) async {
  await tester.runAsync(() async {
    socket.serverSend({
      'version': {'major': 1, 'minor': 0},
      'instance_id': 'i1',
      'seq': _seq++,
      'revision': 1,
      'type': 'conversation_state_changed',
      'payload': {
        'conversation': {
          'conv_id': convId,
          'conv_revision': 1,
          'title': convId == 'c1' ? 'First' : 'Second',
          'is_streaming': isStreaming,
          'auto_approve': false,
        },
        'active_id': activeId,
      },
    });
    await Future<void>.delayed(Duration.zero);
  });
  await tester.pump();
}

void main() {
  testWidgets('chips come only from the server allow-list', (tester) async {
    final (controller, _) = (await tester.runAsync(connectedController))!;
    await tester.pumpWidget(host(controller));
    expect(find.widgetWithText(ActionChip, '/model'), findsOneWidget);
    expect(find.widgetWithText(ActionChip, '/reset'), findsOneWidget);
    expect(find.widgetWithText(ActionChip, '/lite'), findsOneWidget);
    expect(find.widgetWithText(ActionChip, '/run'), findsNothing);
    expect(find.widgetWithText(ActionChip, '/compact'), findsNothing);
  });

  testWidgets('a confirm-gated chip raises a dialog and sends '
      'confirmed: true', (tester) async {
    final (controller, socket) = (await tester.runAsync(connectedController))!;
    await tester.pumpWidget(host(controller));

    await tester.tap(find.widgetWithText(ActionChip, '/reset'));
    await tester.pumpAndSettle();
    expect(find.text('Send /reset?'), findsOneWidget);
    expect(socket.sent.where((f) => f['type'] == 'slash'), isEmpty,
        reason: 'nothing is sent before the dialog is answered');

    await tester.tap(find.widgetWithText(FilledButton, 'Send /reset'));
    await tester.pumpAndSettle();
    final frame = socket.sent.lastWhere((f) => f['type'] == 'slash');
    final payload = frame['payload'] as Map<String, Object?>;
    expect(payload['line'], '/reset');
    expect(payload['confirmed'], isTrue);
  });

  testWidgets('cancelling the confirm dialog sends nothing', (tester) async {
    final (controller, socket) = (await tester.runAsync(connectedController))!;
    await tester.pumpWidget(host(controller));
    await tester.tap(find.widgetWithText(ActionChip, '/reset'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(socket.sent.where((f) => f['type'] == 'slash'), isEmpty);
  });

  testWidgets('an argument-taking chip prefills the composer', (tester) async {
    final (controller, socket) = (await tester.runAsync(connectedController))!;
    await tester.pumpWidget(host(controller));
    await tester.tap(find.widgetWithText(ActionChip, '/model'));
    await tester.pump();
    expect(find.widgetWithText(TextField, '/model '), findsOneWidget);
    expect(socket.sent.where((f) => f['type'] == 'slash'), isEmpty);
  });

  testWidgets('slash_not_allowed renders as a calm inline notice',
      (tester) async {
    final (controller, socket) = (await tester.runAsync(connectedController))!;
    await tester.pumpWidget(host(controller));

    await tester.enterText(find.byType(TextField), '/run build.gaviero');
    await tester.tap(find.byTooltip('Send'));
    await tester.pump();

    final frame = socket.sent.lastWhere((f) => f['type'] == 'slash');
    final commandId = frame['command_id'] as String;
    await tester.runAsync(() async {
      socket.serverSend({
        'version': {'major': 1, 'minor': 0},
        'instance_id': 'i1',
        'seq': _seq++,
        'revision': 1,
        'type': 'command_error',
        'payload': {
          'command_id': commandId,
          'code': 'slash_not_allowed',
          'message': 'denied remotely',
        },
      });
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pump();
    expect(find.textContaining("isn't available from the phone"),
        findsOneWidget);
    expect(find.byType(SnackBar), findsNothing,
        reason: 'policy, not a failure — no scary error surface');
  });

  testWidgets('plain text goes out as send_prompt', (tester) async {
    final (controller, socket) = (await tester.runAsync(connectedController))!;
    await tester.pumpWidget(host(controller));
    await tester.enterText(find.byType(TextField), 'hello agent');
    await tester.tap(find.byTooltip('Send'));
    await tester.pump();
    final frame = socket.sent.lastWhere((f) => f['type'] == 'send_prompt');
    expect((frame['payload'] as Map)['text'], 'hello agent');
    expect((frame['payload'] as Map)['conv_id'], 'c1');
  });

  testWidgets('a turn streaming in another tab does not stop this tab from '
      'sending a prompt', (tester) async {
    final (controller, socket) = (await tester.runAsync(connectedController))!;
    await tester.pumpWidget(host(controller));
    // c2 exists too; the desktop stays on c1.
    await conversationState(tester, socket, convId: 'c2', isStreaming: false);
    // c1 — the desktop-active tab — starts a turn.
    await conversationState(tester, socket, convId: 'c1', isStreaming: true);
    // The user flips to c2 without asking the desktop to switch tabs.
    controller.state.view('c2');
    await tester.pump();

    expect(find.byTooltip('Interrupt'), findsNothing,
        reason: 'a turn in another tab is not this tab\'s turn');
    expect(find.byTooltip('Send'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'second provider prompt');
    await tester.tap(find.byTooltip('Send'));
    await tester.pump();
    final prompt = socket.sent.lastWhere((f) => f['type'] == 'send_prompt');
    expect((prompt['payload'] as Map)['conv_id'], 'c2');
    expect((prompt['payload'] as Map)['text'], 'second provider prompt');

    // Back on the streaming tab the button is Stop again and interrupts that
    // conversation, not whichever tab the desktop happens to show.
    controller.state.view('c1');
    await tester.pump();
    expect(find.byTooltip('Send'), findsNothing);
    expect(find.byTooltip('Interrupt'), findsOneWidget);
    await tester.tap(find.byTooltip('Interrupt'));
    await tester.pump();
    final interrupt = socket.sent.lastWhere((f) => f['type'] == 'interrupt');
    expect((interrupt['payload'] as Map)['conv_id'], 'c1');
  });

  group('@ file completion', () {
    test('fileReferenceAt follows the desktop token rule', () {
      expect(fileReferenceAt('read @src/ma', 12), (start: 5, query: 'src/ma'));
      expect(fileReferenceAt('@', 1), (start: 0, query: ''));
      expect(fileReferenceAt('see @src/main.rs now', 8),
          (start: 4, query: 'src'));
      expect(fileReferenceAt('line\n@lib', 9), (start: 5, query: 'lib'));
      expect(fileReferenceAt('mail me@host', 12), isNull);
      expect(fileReferenceAt('@src/main.rs done', 17), isNull);
      expect(fileReferenceAt('no reference', 12), isNull);
      expect(fileReferenceAt('/model @x', 9), isNull);
    });

    Future<void> reply(WidgetTester tester, CapturingSocket socket,
        Map<String, Object?> request, List<String> files) async {
      await tester.runAsync(() async {
        socket.serverSend({
          'version': {'major': 1, 'minor': 1},
          'instance_id': 'i1',
          'seq': _seq++,
          'revision': 1,
          'type': 'command_result',
          'payload': {
            'command_id': request['command_id'],
            'status': 'completed',
            'result': {
              'query': (request['payload'] as Map)['query'],
              'files': files,
            },
          },
        });
        await Future<void>.delayed(Duration.zero);
      });
      // The reply's continuation runs in the microtask flush that ends the
      // first pump; the frame its setState schedules is drawn by the second.
      await tester.pump();
      await tester.pump();
    }

    List<Map<String, Object?>> completionRequests(CapturingSocket socket) =>
        socket.sent
            .where((f) => f['type'] == 'request_file_completions')
            .toList();

    testWidgets('suggestions replace the chips and a tap inserts the path',
        (tester) async {
      final (controller, socket) = (await tester.runAsync(
        () => connectedController(capabilities: ['file_completions']),
      ))!;
      await tester.pumpWidget(host(controller));

      await tester.enterText(find.byType(TextField), 'please read @src/ma');
      await tester.pump(const Duration(milliseconds: 200));
      final request = completionRequests(socket).single;
      expect(request['payload'], {'query': 'src/ma'});

      await reply(tester, socket, request, ['src/main.rs', 'src/model.rs']);
      expect(find.byKey(const Key('file-suggestions')), findsOneWidget);
      expect(find.text('main.rs'), findsOneWidget);
      expect(find.text('model.rs'), findsOneWidget);
      expect(find.widgetWithText(ActionChip, '/model'), findsNothing);

      await tester.tap(find.text('main.rs'));
      await tester.pump();
      expect(find.widgetWithText(TextField, 'please read @src/main.rs '),
          findsOneWidget);
      expect(find.byKey(const Key('file-suggestions')), findsNothing);
      expect(find.widgetWithText(ActionChip, '/model'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 200));
      expect(completionRequests(socket), hasLength(1),
          reason: 'accepting closes the token; nothing more to complete');
    });

    testWidgets('a reply for a query typed past is dropped and the current '
        'query fetched', (tester) async {
      final (controller, socket) = (await tester.runAsync(
        () => connectedController(capabilities: ['file_completions']),
      ))!;
      await tester.pumpWidget(host(controller));

      await tester.enterText(find.byType(TextField), '@sr');
      await tester.pump(const Duration(milliseconds: 200));
      await tester.enterText(find.byType(TextField), '@src/li');
      await tester.pump(const Duration(milliseconds: 200));
      expect(completionRequests(socket), hasLength(1),
          reason: 'one request in flight at a time');

      await reply(tester, socket, completionRequests(socket).first,
          ['stale.rs']);
      expect(find.text('stale.rs'), findsNothing);
      final second = completionRequests(socket);
      expect(second, hasLength(2));
      expect(second.last['payload'], {'query': 'src/li'});

      await reply(tester, socket, second.last, ['src/lib.rs']);
      expect(find.text('lib.rs'), findsOneWidget);
    });

    testWidgets('a failed request clears the previous matches',
        (tester) async {
      final (controller, socket) = (await tester.runAsync(
        () => connectedController(capabilities: ['file_completions']),
      ))!;
      await tester.pumpWidget(host(controller));

      await tester.enterText(find.byType(TextField), '@src');
      await tester.pump(const Duration(milliseconds: 200));
      await reply(tester, socket, completionRequests(socket).single,
          ['src/main.rs']);
      expect(find.text('main.rs'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '@src/x');
      await tester.pump(const Duration(milliseconds: 200));
      final failed = completionRequests(socket).last;
      await tester.runAsync(() async {
        socket.serverSend({
          'version': {'major': 1, 'minor': 1},
          'instance_id': 'i1',
          'seq': _seq++,
          'revision': 1,
          'type': 'command_error',
          'payload': {
            'command_id': failed['command_id'],
            'code': 'rate_limited',
            'message': 'slow down',
          },
        });
        await Future<void>.delayed(Duration.zero);
      });
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const Key('file-suggestions')), findsNothing);
    });

    testWidgets('a server without file_completions gets no requests',
        (tester) async {
      final (controller, socket) = (await tester.runAsync(connectedController))!;
      await tester.pumpWidget(host(controller));
      await tester.enterText(find.byType(TextField), 'read @src');
      await tester.pump(const Duration(seconds: 1));
      expect(completionRequests(socket), isEmpty);
      expect(find.byKey(const Key('file-suggestions')), findsNothing);
    });
  });

  group('sent-prompt history', () {
    Future<void> message(
      WidgetTester tester,
      CapturingSocket socket, {
      String convId = 'c1',
      required int seq,
      String role = 'user',
      required String content,
      bool truncated = false,
    }) async {
      await tester.runAsync(() async {
        socket.serverSend({
          'version': {'major': 1, 'minor': 0},
          'instance_id': 'i1',
          'seq': _seq++,
          'revision': 1,
          'type': 'message_complete',
          'payload': {
            'conv_id': convId,
            'message': {
              'seq': seq,
              'role': role,
              'content': content,
              'truncated': truncated,
              'tool_calls': <String>[],
              'code_blocks': <Object>[],
            },
          },
        });
        await Future<void>.delayed(Duration.zero);
      });
      await tester.pump();
    }

    /// c1 holds three prompts with answers between them.
    Future<(RemoteController, CapturingSocket)> withPrompts(
      WidgetTester tester, {
      List<String> capabilities = const [],
    }) async {
      final (controller, socket) = (await tester.runAsync(
        () => connectedController(capabilities: capabilities),
      ))!;
      await tester.pumpWidget(host(controller));
      await message(tester, socket, seq: 1, content: 'first prompt');
      await message(tester, socket, seq: 2, role: 'assistant', content: 'a1');
      await message(tester, socket, seq: 3, content: 'second prompt');
      await message(tester, socket, seq: 4, role: 'assistant', content: 'a2');
      await message(tester, socket, seq: 5, content: 'third prompt');
      return (controller, socket);
    }

    String boxText(WidgetTester tester) =>
        tester.widget<TextField>(find.byType(TextField)).controller!.text;

    IconButton arrow(WidgetTester tester, IconData icon) =>
        tester.widget<IconButton>(find.widgetWithIcon(IconButton, icon));

    Future<void> tapArrow(WidgetTester tester, IconData icon) async {
      await tester.tap(find.widgetWithIcon(IconButton, icon));
      await tester.pump();
    }

    testWidgets('no sent prompt, no arrows', (tester) async {
      final (controller, socket) =
          (await tester.runAsync(connectedController))!;
      await tester.pumpWidget(host(controller));
      await message(tester, socket, seq: 1, role: 'assistant', content: 'hi');
      expect(find.byTooltip('Previous prompt'), findsNothing);
      expect(find.byTooltip('Next prompt'), findsNothing);
    });

    testWidgets('↑ walks back through the prompts, ↓ forward, and ↓ past the '
        'newest gives the draft back', (tester) async {
      await withPrompts(tester);
      expect(arrow(tester, Icons.keyboard_arrow_down).onPressed, isNull,
          reason: 'nothing to go forward to before browsing');

      await tester.enterText(find.byType(TextField), 'half typed');
      await tapArrow(tester, Icons.keyboard_arrow_up);
      expect(boxText(tester), 'third prompt');
      await tapArrow(tester, Icons.keyboard_arrow_up);
      expect(boxText(tester), 'second prompt');
      await tapArrow(tester, Icons.keyboard_arrow_up);
      expect(boxText(tester), 'first prompt');
      expect(arrow(tester, Icons.keyboard_arrow_up).onPressed, isNull,
          reason: 'the oldest prompt is the end of the list');

      await tapArrow(tester, Icons.keyboard_arrow_down);
      expect(boxText(tester), 'second prompt');
      await tapArrow(tester, Icons.keyboard_arrow_down);
      expect(boxText(tester), 'third prompt');
      await tapArrow(tester, Icons.keyboard_arrow_down);
      expect(boxText(tester), 'half typed');
      expect(arrow(tester, Icons.keyboard_arrow_down).onPressed, isNull);
    });

    testWidgets('a recalled prompt is edited and sent like any other, and '
        'sending ends browsing', (tester) async {
      final (_, socket) = await withPrompts(tester);
      await tapArrow(tester, Icons.keyboard_arrow_up);
      await tapArrow(tester, Icons.keyboard_arrow_up);
      await tester.enterText(find.byType(TextField), 'second prompt, again');
      await tester.tap(find.byTooltip('Send'));
      await tester.pump();

      final frame = socket.sent.lastWhere((f) => f['type'] == 'send_prompt');
      expect((frame['payload'] as Map)['text'], 'second prompt, again');
      expect(boxText(tester), isEmpty);
      expect(arrow(tester, Icons.keyboard_arrow_down).onPressed, isNull);
      await tapArrow(tester, Icons.keyboard_arrow_up);
      expect(boxText(tester), 'third prompt',
          reason: 'the next ↑ starts again from the newest prompt');
    });

    testWidgets('only the viewed conversation\'s prompts, and a truncated '
        'one is skipped', (tester) async {
      final (controller, socket) = await withPrompts(tester);
      await message(tester, socket,
          seq: 6, content: 'head of a huge prompt', truncated: true);
      await conversationState(tester, socket, convId: 'c2', isStreaming: false);
      await message(tester, socket, convId: 'c2', seq: 1, content: 'c2 only');

      await tapArrow(tester, Icons.keyboard_arrow_up);
      expect(boxText(tester), 'third prompt');

      controller.state.view('c2');
      await tester.pump();
      expect(arrow(tester, Icons.keyboard_arrow_down).onPressed, isNull,
          reason: 'browsing belonged to the other tab');
      await tapArrow(tester, Icons.keyboard_arrow_up);
      expect(boxText(tester), 'c2 only');
      expect(arrow(tester, Icons.keyboard_arrow_up).onPressed, isNull);
    });

    testWidgets('hardware arrow keys follow the desktop rule', (tester) async {
      await withPrompts(tester);
      await tester.showKeyboard(find.byType(TextField));

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(boxText(tester), 'third prompt', reason: 'Up on an empty box');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(boxText(tester), 'second prompt');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(boxText(tester), 'third prompt');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(boxText(tester), isEmpty);

      // Each edit is drawn before the next key, as on a device: the caret
      // keys read the laid-out text.
      Future<void> type(String text) async {
        await tester.enterText(find.byType(TextField), text);
        await tester.pump();
      }

      await type('a draft');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(boxText(tester), 'a draft',
          reason: 'Up never replaces a draft from the keyboard');

      await type('');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(boxText(tester), 'third prompt');
      await type('line one\nline two');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(boxText(tester), 'line one\nline two',
          reason: 'Up below the first line moves the caret first');
    });

    testWidgets('a recalled @path does not ask for completions',
        (tester) async {
      final (_, socket) =
          await withPrompts(tester, capabilities: ['file_completions']);
      await message(tester, socket, seq: 6, content: 'read @src/main.rs');
      await tapArrow(tester, Icons.keyboard_arrow_up);
      expect(boxText(tester), 'read @src/main.rs');
      await tester.pump(const Duration(seconds: 1));
      expect(
          socket.sent.where((f) => f['type'] == 'request_file_completions'),
          isEmpty);
    });
  });

  group(r'$ skill completion', () {
    test('skillReferenceAt follows the desktop token rule', () {
      expect(skillReferenceAt(r'run $re', 7), (start: 4, query: 're'));
      expect(skillReferenceAt(r'$lint', 5), (start: 0, query: 'lint'));
      expect(skillReferenceAt('line\n\$rev', 9), (start: 5, query: 'rev'));
      expect(skillReferenceAt(r'$r', 2), isNull,
          reason: 'two characters before asking, like the desktop');
      expect(skillReferenceAt(r'$', 1), isNull);
      expect(skillReferenceAt(r'cost a$re', 9), isNull);
      expect(skillReferenceAt(r'run \$lint', 10), isNull,
          reason: r'an escaped \$ is literal');
      expect(skillReferenceAt(r'$lint done', 10), isNull);
      expect(skillReferenceAt(r'/model $re', 10), isNull);
    });

    List<Map<String, Object?>> skillRequests(CapturingSocket socket) => socket
        .sent
        .where((f) => f['type'] == 'request_skill_completions')
        .toList();

    Future<void> reply(WidgetTester tester, CapturingSocket socket,
        Map<String, Object?> request, List<Map<String, Object?>> skills) async {
      await tester.runAsync(() async {
        socket.serverSend({
          'version': {'major': 1, 'minor': 8},
          'instance_id': 'i1',
          'seq': _seq++,
          'revision': 1,
          'type': 'command_result',
          'payload': {
            'command_id': request['command_id'],
            'status': 'completed',
            'result': {
              'query': (request['payload'] as Map)['query'],
              'skills': skills,
            },
          },
        });
        await Future<void>.delayed(Duration.zero);
      });
      await tester.pump();
      await tester.pump();
    }

    testWidgets('suggestions show descriptions and a tap inserts the skill',
        (tester) async {
      final (controller, socket) = (await tester.runAsync(
        () => connectedController(
            capabilities: ['file_completions', 'skill_completions']),
      ))!;
      await tester.pumpWidget(host(controller));

      await tester.enterText(find.byType(TextField), r'please $re');
      await tester.pump(const Duration(milliseconds: 200));
      final request = skillRequests(socket).single;
      expect(request['payload'], {'query': 're'});

      await reply(tester, socket, request, [
        {
          'insert': r'$review()',
          'name': 'review',
          'description': 'Review the diff',
          'argument_hint': '<path>',
        },
        {'insert': r'$release', 'name': 'release', 'description': ''},
      ]);
      expect(find.byKey(const Key('skill-suggestions')), findsOneWidget);
      expect(find.text(r'$review()'), findsOneWidget);
      expect(find.text('Review the diff'), findsOneWidget);
      expect(find.text(r'$release'), findsOneWidget);
      expect(find.widgetWithText(ActionChip, '/model'), findsNothing);

      await tester.tap(find.text(r'$review()'));
      await tester.pump();
      expect(find.widgetWithText(TextField, r'please $review() '),
          findsOneWidget);
      expect(find.byKey(const Key('skill-suggestions')), findsNothing);
      await tester.pump(const Duration(milliseconds: 200));
      expect(skillRequests(socket), hasLength(1));
      expect(
          socket.sent.where((f) => f['type'] == 'request_file_completions'),
          isEmpty);
    });

    testWidgets('a reply for a query typed past is dropped', (tester) async {
      final (controller, socket) = (await tester.runAsync(
        () => connectedController(capabilities: ['skill_completions']),
      ))!;
      await tester.pumpWidget(host(controller));

      await tester.enterText(find.byType(TextField), r'$re');
      await tester.pump(const Duration(milliseconds: 200));
      await tester.enterText(find.byType(TextField), r'$rev');
      await tester.pump(const Duration(milliseconds: 200));
      expect(skillRequests(socket), hasLength(1));

      await reply(tester, socket, skillRequests(socket).first, [
        {'insert': r'$release', 'name': 'release', 'description': ''},
      ]);
      expect(find.text(r'$release'), findsNothing);
      final second = skillRequests(socket);
      expect(second, hasLength(2));
      expect(second.last['payload'], {'query': 'rev'});

      await reply(tester, socket, second.last, [
        {'insert': r'$review', 'name': 'review', 'description': 'Review'},
      ]);
      expect(find.text(r'$review'), findsOneWidget);
    });

    testWidgets('a server without skill_completions gets no requests',
        (tester) async {
      final (controller, socket) = (await tester.runAsync(
        () => connectedController(capabilities: ['file_completions']),
      ))!;
      await tester.pumpWidget(host(controller));
      await tester.enterText(find.byType(TextField), r'run $lint');
      await tester.pump(const Duration(seconds: 1));
      expect(skillRequests(socket), isEmpty);
      expect(find.byKey(const Key('skill-suggestions')), findsNothing);
    });
  });
}
