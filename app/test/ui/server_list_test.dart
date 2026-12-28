import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/state/server_status.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/storage/last_seen_store.dart';
import 'package:docker_mobile/src/storage/profile_store.dart';
import 'package:docker_mobile/src/ui/profiles_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_session.dart';
import '../support/stub_session.dart';

ConnectionProfile _agent(String id, {bool encrypted = true, AgentRole role = AgentRole.full, String token = 't'}) =>
    ConnectionProfile(
        id: id,
        name: 'server-$id',
        kind: ConnectionKind.agent,
        agent: AgentCredentials(baseUri: '${encrypted ? 'https' : 'http'}://$id.lan:8443', token: token, role: role));

const _ssh = ConnectionProfile(id: 's', name: 'server-s', kind: ConnectionKind.ssh,
    ssh: SshCredentials(host: 's.lan', port: 2222, username: 'u', authMethod: SshAuthMethod.password));

class _List {
  final InMemoryProfileStore profiles = InMemoryProfileStore();
  final InMemoryLastSeenStore seen = InMemoryLastSeenStore();
  final looked = <String>[];
  final lifecycle = ManualLifecycleSource();
  final session = StubSession(const SessionState());
  Set<String> silent = {};

  Future<void> pump(WidgetTester tester, {double textScale = 1}) => tester.pumpWidget(ProviderScope(
        overrides: [
          sessionProvider.overrideWith((ref) => session),
          profileStoreProvider.overrideWithValue(profiles),
          lastSeenStoreProvider.overrideWithValue(seen),
          lifecycleSourceProvider.overrideWithValue(lifecycle),
          portProbeProvider.overrideWithValue((host, port, _) async {
            looked.add('$host:$port');
            return !silent.contains(host);
          }),
        ],
        child: MaterialApp(
          home: MediaQuery.withClampedTextScaling(
              minScaleFactor: textScale, maxScaleFactor: textScale, child: const ProfilesScreen()),
        ),
      )).then((_) => tester.pumpAndSettle());
}

Finder _on(String server, Finder what) => find.descendant(of: find.widgetWithText(Card, server), matching: what);

void main() {
  testWidgets('a card says where the server is, whether it answers and how it was', (tester) async {
    final list = _List()..silent = {'b.lan'};
    await list.profiles.add(_agent('a'));
    await list.profiles.add(_agent('b', encrypted: false, role: AgentRole.readonly));
    await list.profiles.add(_ssh);
    await list.seen.put('a', LastSeen(at: DateTime.now(), containers: 21, problems: 1));
    await list.seen.put('b', LastSeen(at: DateTime.now().subtract(const Duration(hours: 3, minutes: 5)), containers: 1, problems: 0));
    await list.pump(tester);

    expect(_on('server-a', find.text('a.lan:8443')), findsOneWidget);
    expect(_on('server-a', find.text('21 containers, 1 problem')), findsOneWidget);
    for (final chip in ['Agent', 'Encrypted']) {
      expect(_on('server-a', find.text(chip)), findsOneWidget);
    }
    expect(_on('server-a', find.bySemanticsLabel(RegExp('Answers'))), findsWidgets);
    expect(_on('server-b', find.text('1 container, 3 h ago')), findsOneWidget);
    for (final chip in ['Not encrypted', 'Read-only']) {
      expect(_on('server-b', find.text(chip)), findsOneWidget);
    }
    expect(_on('server-b', find.bySemanticsLabel(RegExp('No answer'))), findsWidgets);
    expect(_on('server-s', find.text('s.lan:2222')), findsOneWidget);
    expect(_on('server-s', find.text('SSH')), findsOneWidget);
    expect(_on('server-s', find.textContaining('container')), findsNothing);
  });

  testWidgets('the last used server comes first, new ones after in the order they were added', (tester) async {
    final list = _List();
    for (final id in ['a', 'b', 'c', 'd']) {
      await list.profiles.add(_agent(id));
    }
    await list.seen.put('b', LastSeen(at: DateTime(2026, 1, 1), containers: 1, problems: 0));
    await list.seen.put('d', LastSeen(at: DateTime(2026, 1, 2), containers: 1, problems: 0));
    await list.pump(tester);
    final names = tester.widgetList<Text>(find.textContaining('server-')).map((t) => t.data).toList();
    expect(names, ['server-d', 'server-b', 'server-a', 'server-c']);
  });

  testWidgets('looks when it opens, on a pull, when the app comes back and when a session ends', (tester) async {
    final list = _List();
    await list.profiles.add(_agent('a'));
    await list.pump(tester);
    expect(list.looked, ['a.lan:8443']);

    list.silent = {'a.lan'};
    await tester.fling(find.text('server-a'), const Offset(0, 400), 1000);
    await tester.pumpAndSettle();
    expect(list.looked, hasLength(2));
    expect(find.bySemanticsLabel(RegExp('No answer')), findsWidgets);

    list.lifecycle.emit(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(list.looked, hasLength(3));

    list.session.setState(const SessionState(status: SessionStatus.connected));
    await tester.pumpAndSettle();
    list.lifecycle.emit(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(list.looked, hasLength(3)); // the list is covered then
    list.session.setState(const SessionState());
    await tester.pumpAndSettle();
    expect(list.looked, hasLength(4));
  });

  testWidgets('Delete asks, and Cancel keeps the server', (tester) async {
    final list = _List();
    await list.profiles.add(_agent('a', token: 'dm1.x'));
    await list.seen.put('a', LastSeen(at: DateTime.now(), containers: 1, problems: 0));
    await list.pump(tester);
    Future<void> choose(String button) async {
      await tester.tap(find.byType(PopupMenuButton<dynamic>).evaluate().isEmpty
          ? find.byTooltip('Show menu')
          : find.byType(PopupMenuButton<dynamic>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(find.text('Delete server-a?'), findsOneWidget);
      expect(find.text('You will have to pair again to use it.'), findsOneWidget);
      await tester.tap(find.text(button));
      await tester.pumpAndSettle();
    }

    await choose('Cancel');
    expect(await list.profiles.list(), hasLength(1));
    await choose('Delete');
    expect(await list.profiles.list(), isEmpty);
    expect(await list.seen.all(), isEmpty);
    expect(find.byIcon(Icons.add), findsOneWidget); // the empty list has one way to add
  });

  testWidgets('fits with large text on a narrow phone', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final list = _List();
    await list.profiles.add(_agent('a-server-with-quite-a-long-name-indeed', encrypted: false, role: AgentRole.readonly));
    await list.seen.put('a-server-with-quite-a-long-name-indeed', LastSeen(at: DateTime(2026), containers: 121, problems: 12));
    await list.pump(tester, textScale: 2);
    expect(tester.takeException(), isNull);
  });
}
