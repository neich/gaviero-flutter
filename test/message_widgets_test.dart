/// Reasoning blocks collapse behind a "Thinking…" header (the raw
/// `<think>` framing never reaches the screen), long code lines wrap
/// instead of scrolling sideways, and code blocks copy to the clipboard.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gaviero_remote/src/protocol/protocol.dart';
import 'package:gaviero_remote/src/ui/message_widgets.dart';

Widget _host(Widget child) => MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(body: ListView(children: [child])),
    );

Message _assistant(String content, {List<CodeBlock> codeBlocks = const []}) =>
    Message(
      seq: 1,
      role: Role.assistant,
      content: content,
      truncated: false,
      toolCalls: const [],
      codeBlocks: codeBlocks,
    );

bool _anyTextContains(WidgetTester tester, String needle) => tester
    .widgetList<RichText>(find.byType(RichText))
    .any((w) => w.text.toPlainText().contains(needle));

void main() {
  testWidgets('a closed think block collapses to a gist and unfolds on tap',
      (tester) async {
    await tester.pumpWidget(_host(MessageBubble(
      message: _assistant(
          'Before.\n<think>\nLooking at the parser first.\nThen the lexer.\n'
          '</think>\nThe answer.'),
    )));

    expect(_anyTextContains(tester, '<think>'), isFalse);
    expect(_anyTextContains(tester, '</think>'), isFalse);
    expect(find.text('Thought'), findsOneWidget);
    expect(_anyTextContains(tester, 'Before.'), isTrue);
    expect(_anyTextContains(tester, 'The answer.'), isTrue);
    // Collapsed: only the one-line gist, flattened.
    expect(find.text('Looking at the parser first. Then the lexer.'),
        findsOneWidget);

    await tester.tap(find.text('Thought'));
    await tester.pump();
    expect(find.text('Looking at the parser first. Then the lexer.'),
        findsNothing);
    expect(_anyTextContains(tester, 'Then the lexer.'), isTrue);
  });

  testWidgets('a streaming think block shows a live Thinking… header',
      (tester) async {
    await tester.pumpWidget(_host(const StreamingBubble(
      text: 'Answer.\n<think>\nfirst step\nsecond step',
      status: null,
      toolCalls: [],
    )));

    expect(find.text('Thinking…'), findsOneWidget);
    expect(_anyTextContains(tester, '<think>'), isFalse);
    expect(find.text('first step second step'), findsOneWidget);
  });

  testWidgets('a server code block inside a think block stays folded',
      (tester) async {
    const content = '<think>\n```rust\nfn main() {}\n```\n</think>\nDone.';
    final start = content.indexOf('```');
    final end = content.lastIndexOf('```') + 3;
    await tester.pumpWidget(_host(MessageBubble(
      message: _assistant(content, codeBlocks: [
        CodeBlock(
            startByte: start,
            endByte: end,
            language: 'rust',
            truncated: false,
            spans: const []),
      ]),
    )));

    expect(find.byType(CodeBlockView), findsNothing);
    expect(find.text('Thought'), findsOneWidget);
    expect(_anyTextContains(tester, 'Done.'), isTrue);
  });

  testWidgets('long code lines wrap instead of scrolling sideways',
      (tester) async {
    final line = 'let value = ${List.filled(60, 'segment').join(' + ')};';
    final content = '```rust\n$line\n```';
    await tester.pumpWidget(_host(MessageBubble(
      message: _assistant(content, codeBlocks: [
        CodeBlock(
            startByte: 0,
            endByte: content.length,
            language: 'rust',
            truncated: false,
            spans: const []),
      ]),
    )));

    expect(find.byType(CodeBlockView), findsOneWidget);
    expect(
        find.descendant(
            of: find.byType(CodeBlockView),
            matching: find.byType(SingleChildScrollView)),
        findsNothing);
    expect(tester.takeException(), isNull);
  });

  group('the copy button', () {
    late List<String> copied;

    setUp(() {
      copied = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
    });

    tearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));

    testWidgets('copies a server code block without fences or a final newline',
        (tester) async {
      const content = 'Run:\n```bash\ncargo build\ncargo test\n```\nDone.';
      final start = content.indexOf('```');
      final end = content.lastIndexOf('```') + 3;
      await tester.pumpWidget(_host(MessageBubble(
        message: _assistant(content, codeBlocks: [
          CodeBlock(
              startByte: start,
              endByte: end,
              language: 'bash',
              truncated: false,
              spans: const []),
        ]),
      )));

      await tester.tap(find.byTooltip('Copy'));
      await tester.pump();
      expect(copied, ['cargo build\ncargo test']);
      expect(find.byIcon(Icons.check), findsOneWidget);

      await tester.pump(const Duration(seconds: 3));
      expect(find.byIcon(Icons.copy), findsOneWidget);
    });

    testWidgets('copies a fence in streaming text', (tester) async {
      await tester.pumpWidget(_host(const StreamingBubble(
        text: 'Here:\n```sh\nls -la\n```\n',
        status: null,
        toolCalls: [],
      )));

      await tester.tap(find.byTooltip('Copy'));
      await tester.pump();
      expect(copied, ['ls -la']);
      await tester.pump(const Duration(seconds: 3));
    });
  });

  testWidgets('streamed fences wrap too', (tester) async {
    final line = List.filled(80, 'x').join('_');
    await tester.pumpWidget(_host(StreamingBubble(
      text: 'Here:\n```\n$line\n```\n',
      status: null,
      toolCalls: const [],
    )));

    expect(find.byType(SingleChildScrollView), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
