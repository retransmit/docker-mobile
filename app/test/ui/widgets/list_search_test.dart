import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/ui/widgets/list_search.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_transport.dart';
import '../../support/stub_session.dart';

const _key = 'things';

Future<(ProviderContainer, StubSession)> _pump(WidgetTester tester,
    {List<int>? counts = const [3, 2], bool enabled = true}) async {
  final session = StubSession(SessionState(status: SessionStatus.connected, transport: FakeTransport(), sessionId: 1));
  await tester.pumpWidget(ProviderScope(
    overrides: [sessionProvider.overrideWith((ref) => session)],
    child: MaterialApp(
      home: Scaffold(
        appBar: const SearchAppBar(title: 'Things', listKey: _key),
        body: Column(children: [
          FilterChips(listKey: _key, labels: const ['All', 'Running'], counts: counts, enabled: enabled),
          const Expanded(child: NothingMatches(listKey: _key)),
        ]),
      ),
    ),
  ));
  return (ProviderScope.containerOf(tester.element(find.byType(FilterChips))), session);
}

void main() {
  testWidgets('the icon opens a focused field, and closing it clears the text', (tester) async {
    final (container, _) = await _pump(tester);
    expect(find.text('Things'), findsOneWidget);
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    expect(find.text('Things'), findsNothing);
    expect(tester.testTextInput.isVisible, isTrue);
    await tester.enterText(find.byType(TextField), 'son');
    expect(container.read(listQueryProvider(_key)).search, 'son');
    await tester.tap(find.byTooltip('Close search'));
    await tester.pumpAndSettle();
    expect(find.text('Things'), findsOneWidget);
    expect(container.read(listQueryProvider(_key)).search, '');
  });

  testWidgets('chips show their counts and one is chosen at a time', (tester) async {
    final (container, _) = await _pump(tester);
    expect(find.text('All 3'), findsOneWidget);
    await tester.tap(find.text('Running 2'));
    await tester.pump();
    expect(container.read(listQueryProvider(_key)).filter, 1);
    expect(tester.widgetList<ChoiceChip>(find.byType(ChoiceChip)).map((c) => c.selected), [false, true]);
  });

  testWidgets('without the numbers only All can be chosen', (tester) async {
    await _pump(tester, counts: null, enabled: false);
    expect(tester.widgetList<ChoiceChip>(find.byType(ChoiceChip)).map((c) => c.onSelected != null), [true, false]);
    expect(find.text('Running'), findsOneWidget);
  });

  testWidgets('the button under "Nothing matches" clears both', (tester) async {
    final (container, _) = await _pump(tester);
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'son');
    await tester.tap(find.text('Running 2'));
    await tester.pump();
    expect(find.text('Nothing matches'), findsOneWidget);
    await tester.tap(find.text('Clear search and filter'));
    await tester.pumpAndSettle();
    final query = container.read(listQueryProvider(_key));
    expect((query.search, query.filter), ('', 0));
    expect(find.text('son'), findsNothing);
  });

  testWidgets('a reconnect keeps the query, a new connection starts without one', (tester) async {
    final (container, session) = await _pump(tester);
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'son');
    session.setState(session.state.copyWith(status: SessionStatus.reconnecting, attempt: 1));
    await tester.pump();
    session.setState(session.state.copyWith(status: SessionStatus.connected, transport: FakeTransport()));
    await tester.pumpAndSettle();
    expect(container.read(listQueryProvider(_key)).search, 'son');
    expect(find.text('son'), findsOneWidget);
    session.setState(SessionState(status: SessionStatus.connected, transport: FakeTransport(), sessionId: 2));
    await tester.pumpAndSettle();
    expect(container.read(listQueryProvider(_key)).search, '');
    expect(find.text('Things'), findsOneWidget);
  });

  testWidgets('chips that need less than the width begin at the left', (tester) async {
    await _pump(tester);
    expect(tester.getTopLeft(find.byType(ChoiceChip).first).dx, 16);
  });
}
