import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/transport/transport.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/state/theme_provider.dart';
import 'package:docker_mobile/src/storage/settings_store.dart';
import 'package:docker_mobile/src/ui/logs_screen.dart';
import 'package:super_sliver_list/super_sliver_list.dart';

import '../support/fake_transport.dart';
import '../support/stub_session.dart';

List<int> frame(int type, List<int> p) {
  final n = p.length;
  return [type, 0, 0, 0, (n >> 24) & 0xff, (n >> 16) & 0xff, (n >> 8) & 0xff, n & 0xff, ...p];
}

FakeTransport logsFake({List<int>? logBytes}) => FakeTransport()
  ..onGet('/containers/a/json', (_) => http.Response(
        '{"Id":"a","Name":"/web","Config":{"Image":"nginx","Tty":false},"State":{"Status":"running"}}',
        200,
      ))
  ..onStream('/containers/a/logs', (_) {
    final bytes = logBytes ??
        [...frame(1, utf8.encode('hello-out\n')), ...frame(2, utf8.encode('oops-err\n'))];
    return Stream.value(bytes);
  });

Widget _wrap(Transport t) => ProviderScope(
      overrides: [transportProvider.overrideWith((ref) => t)],
      child: const MaterialApp(home: LogsScreen(containerId: 'a', containerName: 'web')),
    );

void main() {
  testWidgets('renders streamed log lines', (tester) async {
    await tester.pumpWidget(_wrap(logsFake()));
    await tester.pumpAndSettle();

    expect(find.text('web'), findsOneWidget); // app bar title
    expect(find.textContaining('hello-out', findRichText: true), findsOneWidget);
    expect(find.textContaining('oops-err', findRichText: true), findsOneWidget);
  });

  testWidgets('search can leave only the matching lines', (tester) async {
    await tester.pumpWidget(_wrap(logsFake()));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'oops');
    await tester.tap(find.byTooltip('Only matching lines'));
    await tester.pumpAndSettle();

    expect(find.textContaining('oops-err', findRichText: true), findsOneWidget);
    expect(find.textContaining('hello-out', findRichText: true), findsNothing);
  });

  testWidgets('jump-to-latest FAB appears when scrolled up', (tester) async {
    final many = '${List.generate(200, (i) => 'line$i').join('\n')}\n';
    await tester.pumpWidget(_wrap(logsFake(logBytes: frame(1, utf8.encode(many)))));
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.arrow_downward), findsNothing); // at bottom
    await tester.drag(find.byType(SuperListView), const Offset(0, 400)); // scroll toward top
    await tester.pump();

    expect(find.byIcon(Icons.arrow_downward), findsOneWidget);
  });

  testWidgets('the tail menu refetches with the chosen size, and with All', (tester) async {
    final t = logsFake();
    await tester.pumpWidget(_wrap(t));
    await tester.pumpAndSettle();
    List<RecordedCall> opens() => t.calls.where((c) => c.method == 'STREAM').toList();
    expect(opens(), hasLength(1));

    await tester.tap(find.byTooltip('Tail'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Tail 100'));
    await tester.pumpAndSettle();
    expect(opens(), hasLength(2));
    expect(opens().last.query!['tail'], '100');

    await tester.tap(find.byTooltip('Tail'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('All'));
    await tester.pumpAndSettle();
    expect(opens(), hasLength(3));
    expect(opens().last.query!['tail'], 'all');
  });

  testWidgets('a failed first inspect shows the error banner with Retry', (tester) async {
    final t = FakeTransport()
      ..onGet('/containers/a/json', (_) => http.Response('{"message":"No such container: a"}', 404));
    await tester.pumpWidget(_wrap(t));
    await tester.pumpAndSettle();

    expect(find.byType(MaterialBanner), findsOneWidget);
    expect(find.text('No such container: a'), findsOneWidget);
    expect(t.calls.where((c) => c.method == 'STREAM'), isEmpty); // no body, so no log stream

    await tester.tap(find.widgetWithText(TextButton, 'Retry'));
    await tester.pumpAndSettle();
    expect(t.calls.where((c) => c.method == 'GET'), hasLength(2)); // Retry asks the daemon again
    expect(find.byType(MaterialBanner), findsOneWidget);
  });

  testWidgets('a reconnecting session shows the reconnecting row and keeps the lines', (tester) async {
    late StreamController<List<int>> logs; // the most recently opened log stream
    final t = logsFake()..onStream('/containers/a/logs', (_) => (logs = StreamController<List<int>>()).stream);
    final connected = SessionState(status: SessionStatus.connected, transport: t, sessionId: 1);
    final stub = StubSession(connected);
    await tester.pumpWidget(ProviderScope(
      overrides: [sessionProvider.overrideWith((ref) => stub)],
      child: const MaterialApp(home: LogsScreen(containerId: 'a', containerName: 'web')),
    ));
    await tester.pumpAndSettle();
    logs.add(frame(1, utf8.encode('hello-out\n')));
    await tester.pumpAndSettle();
    expect(find.textContaining('hello-out', findRichText: true), findsOneWidget);
    expect(find.text('Reconnecting stream...'), findsNothing);

    stub.setState(connected.copyWith(status: SessionStatus.reconnecting, attempt: 1));
    await tester.pump();
    expect(find.text('Reconnecting stream...'), findsOneWidget);
    expect(find.textContaining('hello-out', findRichText: true), findsOneWidget);

    stub.setState(connected);
    await tester.pumpAndSettle();
    expect(find.text('Reconnecting stream...'), findsNothing);
  });

  testWidgets('a session that gave up shows Connection lost in place of the reconnecting row', (tester) async {
    late StreamController<List<int>> logs; // the most recently opened log stream
    final t = logsFake()..onStream('/containers/a/logs', (_) => (logs = StreamController<List<int>>()).stream);
    final connected = SessionState(status: SessionStatus.connected, transport: t, sessionId: 1);
    final stub = StubSession(connected);
    await tester.pumpWidget(ProviderScope(
      overrides: [sessionProvider.overrideWith((ref) => stub)],
      child: const MaterialApp(home: LogsScreen(containerId: 'a', containerName: 'web')),
    ));
    await tester.pumpAndSettle();
    logs.add(frame(1, utf8.encode('hello-out\n')));
    await tester.pumpAndSettle();

    // While the session retries, the stream waits for it and says so.
    stub.setState(connected.copyWith(status: SessionStatus.reconnecting, attempt: 1));
    await tester.pump();
    expect(find.text('Reconnecting stream...'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('Connection lost'), findsNothing);

    // Once it gives up, nothing is reconnecting any more.
    stub.setState(connected.copyWith(status: SessionStatus.failed));
    await tester.pump();
    expect(find.text('Connection lost'), findsOneWidget);
    expect(find.byIcon(Icons.cloud_off), findsOneWidget);
    expect(find.text('Reconnecting stream...'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.textContaining('hello-out', findRichText: true), findsOneWidget);
  });

  group('searching', () {
    const count = 300;
    List<int> bytes() => frame(1, utf8.encode([
          for (var i = 0; i < count; i++) i % 100 == 50 ? 'needle number $i' : 'line $i',
        ].map((l) => '$l\n').join()));

    Future<StreamController<List<int>>> open(WidgetTester tester, {double scale = 1}) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final logs = StreamController<List<int>>();
      addTearDown(logs.close);
      final t = logsFake()..onStream('/containers/a/logs', (_) => logs.stream);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          transportProvider.overrideWith((ref) => t),
          settingsStoreProvider.overrideWithValue(InMemorySettingsStore()),
        ],
        child: MaterialApp(
          home: Builder(builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
                child: const LogsScreen(containerId: 'a', containerName: 'web'),
              )),
        ),
      ));
      await tester.pumpAndSettle();
      logs.add(bytes());
      await tester.pumpAndSettle();
      return logs;
    }

    Finder line(String text) => find.textContaining(text, findRichText: true);
    Future<void> search(WidgetTester tester, String text) async {
      await tester.tap(find.byTooltip('Search'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), text);
      await tester.pumpAndSettle();
    }

    double middle(WidgetTester tester, String text) => tester.getCenter(line(text)).dy;

    testWidgets('steps through the matches and shows each in the middle', (tester) async {
      await open(tester);
      await search(tester, 'needle');
      expect(find.text('3 of 3'), findsOneWidget);
      expect(middle(tester, 'needle number 250'), inInclusiveRange(200, 700));
      await tester.tap(find.byTooltip('Previous match'));
      await tester.pumpAndSettle();
      expect(find.text('2 of 3'), findsOneWidget);
      expect(middle(tester, 'needle number 150'), inInclusiveRange(300, 600));
      expect(line('line 151'), findsOneWidget); // the lines around it stay
      await tester.tap(find.byTooltip('Previous match'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Previous match')); // round to the newest
      await tester.pumpAndSettle();
      expect(find.text('3 of 3'), findsOneWidget);
      expect(line('needle number 250'), findsOneWidget);
    });

    testWidgets('a match is not scrolled away by new lines, until the arrow goes back to them', (tester) async {
      final logs = await open(tester);
      await search(tester, 'needle');
      logs.add(frame(1, utf8.encode('newest needle\n')));
      await tester.pumpAndSettle();
      expect(find.text('3 of 4'), findsOneWidget);
      expect(line('needle number 250'), findsOneWidget);
      expect(line('newest needle'), findsNothing);
      await tester.tap(find.byIcon(Icons.arrow_downward));
      await tester.pumpAndSettle();
      expect(line('newest needle'), findsOneWidget);
      logs.add(frame(1, utf8.encode('still following\n')));
      await tester.pumpAndSettle();
      expect(line('still following'), findsOneWidget);
    });

    testWidgets('nothing found: 0 of 0 and no arrows', (tester) async {
      await open(tester);
      await search(tester, 'nowhere');
      expect(find.text('0 of 0'), findsOneWidget);
      for (final tip in ['Previous match', 'Next match']) {
        expect(tester.widget<IconButton>(find.ancestor(of: find.byTooltip(tip), matching: find.byType(IconButton))).onPressed,
            isNull);
      }
    });

    testWidgets('only the matching lines, and closing the search brings all back', (tester) async {
      await open(tester);
      await search(tester, 'needle');
      await tester.tap(find.byTooltip('Only matching lines'));
      await tester.pumpAndSettle();
      expect(line('needle number'), findsNWidgets(3));
      expect(line('line 249'), findsNothing);
      await tester.tap(find.byTooltip('Close search'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(line('line 249'), findsOneWidget); // still around the match it was at
    });

    testWidgets('fits at 200 percent text', (tester) async {
      await open(tester, scale: 2);
      await search(tester, 'needle');
      expect(tester.takeException(), isNull);
    });
  });

  group('a line', () {
    late InMemorySettingsStore settings;
    setUp(() => settings = InMemorySettingsStore());
    Future<void> pump(WidgetTester tester, String text) async {
      await tester.pumpWidget(ProviderScope(
        key: UniqueKey(),
        overrides: [
          transportProvider.overrideWith((ref) => logsFake(logBytes: frame(1, utf8.encode(text)))),
          settingsStoreProvider.overrideWithValue(settings),
        ],
        child: const MaterialApp(home: LogsScreen(containerId: 'a', containerName: 'web')),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('is copied by holding it, alone or with its time', (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await pump(tester, '2026-01-02T03:04:05.000000001Z \x1b[32mgreen\x1b[0m text\n');
      await tester.longPress(find.textContaining('green text', findRichText: true));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      expect(copied, 'green text');
      await tester.longPress(find.textContaining('green text', findRichText: true));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy with time'));
      await tester.pumpAndSettle();
      expect(copied, '${DateTime.utc(2026, 1, 2, 3, 4, 5).toLocal().toIso8601String()} green text');
    });

    testWidgets('that is long scrolls sideways with the others when wrapping is off, and that is remembered',
        (tester) async {
      final long = '${'x' * 400}END';
      await pump(tester, 'short\n$long\n');
      double height() => tester.getSize(find.textContaining('END', findRichText: true)).height;
      final wrapped = height();
      await tester.tap(find.byTooltip('Do not wrap lines'));
      await tester.pumpAndSettle();
      expect(height(), lessThan(wrapped / 2));
      expect(await settings.loadLogWrap(), isFalse);
      final before = tester.getTopLeft(find.textContaining('short', findRichText: true)).dx;
      await tester.dragFrom(tester.getTopLeft(find.byType(SuperListView)) + const Offset(300, 5), const Offset(-200, 0));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.textContaining('short', findRichText: true)).dx, lessThan(before - 100));

      await pump(tester, 'short\n$long\n');
      expect(find.byTooltip('Wrap lines'), findsOneWidget);
      expect(height(), lessThan(wrapped / 2));
    });

    testWidgets('a match far to the right is brought into view when wrapping is off', (tester) async {
      await settings.saveLogWrap(false);
      await pump(tester, '${'x' * 400}END\n');
      await tester.tap(find.byTooltip('Search'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'END');
      await tester.pumpAndSettle();
      final scroll = tester.widgetList<SingleChildScrollView>(find.byType(SingleChildScrollView))
          .firstWhere((s) => s.scrollDirection == Axis.horizontal);
      expect(scroll.controller!.offset, greaterThan(1000));
    });
  });

  group('a busy log', () {
    late StreamController<List<int>> logs;
    var sent = 0;
    void send(int n) => logs.add(frame(1, utf8.encode([for (var i = 0; i < n; i++) 'line ${sent++};\n'].join())));
    Future<void> open(WidgetTester tester) async {
      sent = 0;
      logs = StreamController<List<int>>();
      addTearDown(logs.close);
      await tester.pumpWidget(_wrap(logsFake()..onStream('/containers/a/logs', (_) => logs.stream)));
      await tester.pumpAndSettle();
      send(5000);
      await tester.pumpAndSettle();
    }

    testWidgets('holding a line copies that line, though newer ones push it up', (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await open(tester);
      final press = await tester.startGesture(tester.getCenter(find.textContaining('line 4980;', findRichText: true)));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        send(1);
        await tester.pump();
      }
      await press.up();
      await tester.pumpAndSettle();
      expect(find.descendant(of: find.byType(BottomSheet), matching: find.textContaining('line 4980;')), findsOneWidget);
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      expect(copied, 'line 4980;');
    });

    testWidgets('can be dragged away from its end', (tester) async {
      await open(tester);
      final drag = await tester.startGesture(tester.getCenter(find.byType(SuperListView)));
      for (var i = 0; i < 40; i++) {
        await drag.moveBy(const Offset(0, 6));
        send(1);
        await tester.pump(const Duration(milliseconds: 16));
      }
      await drag.up();
      await tester.pumpAndSettle();
      expect(find.byTooltip('Newest line'), findsOneWidget);
      await tester.tap(find.byTooltip('Newest line'));
      await tester.pumpAndSettle();
      send(1);
      await tester.pumpAndSettle();
      expect(find.textContaining('line ${sent - 1};', findRichText: true), findsOneWidget);
    });
  });

  testWidgets('a log at its end stays there when the keyboard opens, one scrolled up stays where it is', (tester) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final many = [for (var i = 0; i < 200; i++) 'line $i;\n'].join();
    await tester.pumpWidget(_wrap(logsFake(logBytes: frame(1, utf8.encode(many)))));
    await tester.pumpAndSettle();
    final last = find.textContaining('line 199;', findRichText: true);
    expect(last.hitTestable(), findsOneWidget);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    expect(last.hitTestable(), findsOneWidget);
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    await tester.drag(find.byType(SuperListView), const Offset(0, 1000));
    await tester.pumpAndSettle();
    expect(last, findsNothing);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    expect(last, findsNothing);
  });
}
