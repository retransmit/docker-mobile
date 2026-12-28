import 'dart:async';

import 'package:docker_mobile/main.dart';
import 'package:docker_mobile/src/lock/app_lock.dart';
import 'package:docker_mobile/src/storage/lock_store.dart';
import 'package:docker_mobile/src/connect/pair_flow.dart';
import 'package:docker_mobile/src/pairing/pairing_client.dart';
import 'package:docker_mobile/src/pairing/pairing_link.dart';
import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/state/theme_provider.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/storage/profile_store.dart';
import 'package:docker_mobile/src/storage/settings_store.dart';
import 'package:docker_mobile/src/transport/server_identity.dart';
import 'package:docker_mobile/src/ui/widgets/server_card.dart';
import 'package:docker_mobile/src/ui/home_screen.dart';
import 'package:docker_mobile/src/ui/pairing/pair_screen.dart';
import 'package:docker_mobile/src/ui/pairing/scan_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_session.dart';

final _f = 'A' * 43;
final _link = 'dockermobile://pair?v=1&c=K7QM2XPA9TRC&f=$_f&h=nas.lan&p=8443&n=nas';
const _old = ConnectionProfile(id: 'o', name: 'Old', kind: ConnectionKind.agent,
    agent: AgentCredentials(baseUri: 'https://nas.lan:9443', token: 'dm1.0a1b2c3d.x', pinnedFingerprint: 'X'));

class _FailingStore extends InMemoryProfileStore {
  bool fail = true;
  @override
  Future<void> add(ConnectionProfile profile) async {
    if (fail) throw StateError('storage is full');
    return super.add(profile);
  }
}

/// The whole app with a pairing that is answered by [pair].
class _App {
  final links = StreamController<String>();
  final requests = <PairingRequest>[];
  late void Function(String) scan;
  ProfileStore store = InMemoryProfileStore();
  Future<AgentCredentials> Function(PairingRequest) pair = (r) async => AgentCredentials(
      baseUri: r.baseUri.toString(), token: 'dm1.aaaaaaaa.new', pinnedFingerprint: r.fingerprint ?? 'SEEN', deviceId: 'aaaaaaaa');
  late FakeTransportFactory factory;
  late ProviderContainer container;

  Future<void> start(WidgetTester tester, {List<Object> daemons = const [], List<ConnectionProfile> saved = const []}) async {
    for (final p in saved) {
      await store.add(p);
    }
    factory = FakeTransportFactory(daemons);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        profileStoreProvider.overrideWithValue(store),
        settingsStoreProvider.overrideWithValue(InMemorySettingsStore()),
        transportFactoryProvider.overrideWithValue(factory),
        lifecycleSourceProvider.overrideWithValue(ManualLifecycleSource()),
        reconnectPolicyProvider.overrideWithValue(immediatePolicy()),
        lockStoreProvider.overrideWithValue(InMemoryLockStore()),
        openedLinksProvider.overrideWithValue(links.stream),
        pairProvider.overrideWithValue((r) {
          requests.add(r);
          return pair(r);
        }),
        scannerProvider.overrideWithValue((onText) {
          scan = onText;
          return const SizedBox.expand();
        }),
      ],
      child: const DockerMobileApp(),
    ));
    await tester.pumpAndSettle();
    container = ProviderScope.containerOf(tester.element(find.byType(PairLinkHost)));
  }

  SessionState get session => container.read(sessionProvider);
}

Future<void> _tap(WidgetTester tester, Finder f) async {
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
  await tester.tap(f);
  await tester.pumpAndSettle();
}

Finder _pairButton() => find.widgetWithText(FilledButton, 'Pair');
Finder _field(String label) => find.widgetWithText(TextField, label);

void main() {
  testWidgets('scan, confirm, connected', (tester) async {
    final app = _App();
    await app.start(tester, daemons: [FakeDaemon().transport]);
    await _tap(tester, find.byIcon(Icons.add));
    await _tap(tester, find.text('Scan QR code'));
    app.scan('https://example.com');
    await tester.pump();
    expect(find.textContaining('not from a docker-mobile agent'), findsOneWidget);
    app.scan(_link);
    app.scan(_link); // the camera sees it more than once
    await tester.pumpAndSettle();
    // Nothing happens before the user has seen where this leads.
    expect(app.requests, isEmpty);
    expect(find.text('nas.lan:8443'), findsOneWidget);
    expect(find.text(displayFingerprint(_f)), findsOneWidget);
    await _tap(tester, _pairButton());
    final r = app.requests.single;
    expect((r.host, r.port, r.fingerprint, r.code, r.security),
        ('nas.lan', 8443, _f, 'K7QM2XPA9TRC', PairingSecurity.agentCertificate));
    expect(find.byType(HomeScreen), findsOneWidget);
    final saved = (await app.store.list()).single;
    expect((saved.name, saved.agent!.token, saved.agent!.pinnedFingerprint), ('nas', 'dm1.aaaaaaaa.new', _f));
    expect(app.factory.profiles.single.id, saved.id);
  });

  testWidgets('a typed code, and what is wrong with it', (tester) async {
    final app = _App();
    await app.start(tester, daemons: [FakeDaemon().transport]);
    await _tap(tester, find.byIcon(Icons.add));
    await _tap(tester, find.text('Enter pairing code'));
    await _tap(tester, _pairButton());
    expect(find.text('Enter the address of the agent'), findsOneWidget);
    await tester.enterText(_field('Host / IP'), 'https://nas');
    await _tap(tester, _pairButton());
    expect(find.textContaining('without a scheme'), findsOneWidget);
    await tester.enterText(_field('Host / IP'), 'nas');
    await _tap(tester, _pairButton());
    expect(find.textContaining('12 characters'), findsOneWidget);
    await tester.enterText(_field('Pairing code'), 'k7qm-2xpa-9trc');
    app.pair = (_) async => throw const PairingException('The pairing code is wrong.');
    await _tap(tester, _pairButton());
    expect(find.text('The pairing code is wrong.'), findsOneWidget);
    expect(await app.store.list(), isEmpty);
    app.pair = (r) async => AgentCredentials(baseUri: r.baseUri.toString(), token: 'dm1.a.b', pinnedFingerprint: 'SEEN');
    await _tap(tester, _pairButton());
    final r = app.requests.last;
    expect((r.host, r.port, r.fingerprint, r.code), ('nas', 8443, null, 'K7QM2XPA9TRC'));
    expect(find.byType(HomeScreen), findsOneWidget);
    expect((await app.store.list()).single.name, 'nas');
  });

  testWidgets('without encryption the user has to agree', (tester) async {
    final app = _App();
    await app.start(tester, daemons: [FakeDaemon().transport]);
    app.links.add('dockermobile://pair?v=1&c=K7QM2XPA9TRC&s=http&h=nas&p=80');
    await tester.pumpAndSettle();
    await _tap(tester, _pairButton());
    expect(app.requests, isEmpty);
    await _tap(tester, find.byType(CheckboxListTile));
    await _tap(tester, _pairButton());
    expect(app.requests.single.security, PairingSecurity.none);
  });

  testWidgets('too many attempts: the button waits as long as the agent said', (tester) async {
    final app = _App()..pair = (_) async => throw const PairingException('Too many.', retryAfter: Duration(seconds: 30));
    await app.start(tester);
    app.links.add(_link);
    await tester.pumpAndSettle();
    await _tap(tester, _pairButton());
    expect(tester.widget<FilledButton>(_pairButton()).onPressed, isNull);
    await tester.pump(const Duration(seconds: 31));
    expect(tester.widget<FilledButton>(_pairButton()).onPressed, isNotNull);
  });

  testWidgets('a token that could not be saved is not lost', (tester) async {
    final store = _FailingStore();
    final app = _App()..store = store;
    await app.start(tester, daemons: [FakeDaemon().transport]);
    app.links.add(_link);
    await tester.pumpAndSettle();
    await _tap(tester, _pairButton());
    expect(find.textContaining('could not be saved'), findsOneWidget);
    store.fail = false;
    await _tap(tester, find.widgetWithText(FilledButton, 'Save'));
    expect(app.requests, hasLength(1));
    expect((await store.list()).single.agent!.token, 'dm1.aaaaaaaa.new');
    expect(find.byType(HomeScreen), findsOneWidget);
  });

  testWidgets('a link never pairs by itself, and a broken one says so', (tester) async {
    final app = _App();
    await app.start(tester);
    app.links.add('dockermobile://pair?v=1');
    await tester.pumpAndSettle();
    expect(find.byType(PairScreen), findsNothing);
    expect(find.textContaining('not a valid pairing code'), findsOneWidget);
    app.links.add(_link);
    await tester.pumpAndSettle();
    expect(find.byType(PairScreen), findsOneWidget);
    expect(find.textContaining('A link opened this'), findsOneWidget);
    // Another one while the user is reading changes nothing.
    app.links.add(_link.replaceFirst('nas.lan', 'evil.lan'));
    await tester.pumpAndSettle();
    expect(find.text('nas.lan:8443'), findsOneWidget);
    expect(find.textContaining('evil'), findsNothing);
    expect(app.requests, isEmpty);
  });

  testWidgets('of two links at the same moment only the first opens', (tester) async {
    final app = _App();
    await app.start(tester);
    app.links
      ..add(_link)
      ..add(_link.replaceFirst('nas.lan', 'evil.lan'));
    await tester.pumpAndSettle();
    expect(find.byType(PairScreen, skipOffstage: false), findsOneWidget);
    expect(find.text('nas.lan:8443'), findsOneWidget);
    // Once it is closed, the next one opens again.
    await tester.pageBack();
    await tester.pumpAndSettle();
    app.links.add(_link);
    await tester.pumpAndSettle();
    expect(find.byType(PairScreen), findsOneWidget);
  });

  testWidgets('a link cannot cover a pairing that the user started', (tester) async {
    final app = _App();
    await app.start(tester, daemons: [FakeDaemon().transport]);
    final evil = _link.replaceFirst('nas.lan', 'evil.lan');
    await _tap(tester, find.byIcon(Icons.add));
    await _tap(tester, find.text('Scan QR code'));
    app.links.add(evil);
    await tester.pumpAndSettle();
    expect(find.byType(PairScreen), findsNothing);
    app.scan(_link);
    await tester.pumpAndSettle();
    expect(find.textContaining('A link opened this'), findsNothing);
    app.links.add(evil);
    await tester.pumpAndSettle();
    await _tap(tester, _pairButton());
    expect(app.requests.single.host, 'nas.lan');
  });

  testWidgets('a token that arrives when the screen is gone is saved all the same', (tester) async {
    final answer = Completer<AgentCredentials>();
    final app = _App()..pair = (_) => answer.future;
    await app.start(tester);
    app.links.add(_link);
    await tester.pumpAndSettle();
    await tester.ensureVisible(_pairButton());
    await tester.pumpAndSettle();
    await tester.tap(_pairButton());
    await tester.pump();
    tester.state<NavigatorState>(find.byType(Navigator).first).popUntil((r) => r.isFirst);
    await tester.pumpAndSettle();
    expect(find.byType(PairScreen), findsNothing);
    answer.complete(const AgentCredentials(baseUri: 'https://nas.lan:8443', token: 'dm1.late.x', pinnedFingerprint: 'F'));
    await tester.pumpAndSettle();
    expect((await app.store.list()).single.agent!.token, 'dm1.late.x');
    expect(find.text('nas'), findsOneWidget);
  });

  testWidgets('pairing again says when the code is of another agent, and takes its port', (tester) async {
    final app = _App();
    const saved = ConnectionProfile(id: 'o', name: 'Old', kind: ConnectionKind.agent,
        agent: AgentCredentials(baseUri: 'https://nas.lan', token: 'dm1.a.b', pinnedFingerprint: 'X'));
    await app.start(tester, saved: const [saved]);
    await _tap(tester, find.byType(PopupMenuButton<ServerMenu>));
    await _tap(tester, find.text('Pair again'));
    expect(tester.widget<TextField>(_field('Port')).controller!.text, '443');
    await _tap(tester, find.byTooltip('Scan QR code'));
    app.scan('dockermobile://pair?v=1&c=K7QM2XPA9TRC&f=$_f&p=9999');
    await tester.pumpAndSettle();
    expect(find.textContaining('another agent than the one saved as "Old"'), findsOneWidget);
    expect(tester.widget<TextField>(_field('Port')).controller!.text, '9999');
    // A code for a proxy names no agent at all: that is said as well.
    await tester.pageBack();
    await tester.pumpAndSettle();
    await _tap(tester, find.byType(PopupMenuButton<ServerMenu>));
    await _tap(tester, find.text('Pair again'));
    await _tap(tester, find.byTooltip('Scan QR code'));
    app.scan('dockermobile://pair?v=1&c=K7QM2XPA9TRC&s=https&h=evil.lan');
    await tester.pumpAndSettle();
    expect(find.textContaining('another agent than the one saved as "Old"'), findsOneWidget);
  });

  testWidgets('a link while connected: the old connection ends only when the new one is there', (tester) async {
    final first = FakeDaemon(), second = FakeDaemon(), third = FakeDaemon();
    final app = _App();
    await app.start(tester, saved: const [_old], daemons: [first.transport, second.transport, third.transport]);
    await _tap(tester, find.text('Old'));
    expect(find.byType(HomeScreen), findsOneWidget);
    app.links.add(_link);
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(app.session.status, SessionStatus.connected);
    expect(first.transport.closed, isFalse);

    app.links.add(_link);
    await tester.pumpAndSettle();
    await _tap(tester, _pairButton());
    expect(first.transport.closed, isTrue);
    expect(app.session.status, SessionStatus.connected);
    expect(app.session.transport, same(second.transport));
    expect(find.byType(HomeScreen), findsOneWidget);
    // And a further link works from here.
    app.links.add(_link);
    await tester.pumpAndSettle();
    await _tap(tester, _pairButton());
    expect(app.session.transport, same(third.transport));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(app.session.status, SessionStatus.disconnected);
    expect(find.byType(HomeScreen), findsNothing);
  });

  testWidgets('a removed phone can be paired again from the list', (tester) async {
    final app = _App();
    await app.start(tester, saved: const [_old], daemons: [FakeDaemon(pingStatus: 401).transport, FakeDaemon().transport]);
    await _tap(tester, find.text('Old'));
    expect(find.textContaining('was removed from the agent'), findsOneWidget);
    await _tap(tester, find.text('Pair again'));
    expect(tester.widget<TextField>(_field('Host / IP')).controller!.text, 'nas.lan');
    expect(tester.widget<TextField>(_field('Port')).controller!.text, '9443');
    await tester.enterText(_field('Pairing code'), 'K7QM2XPA9TRC');
    await _tap(tester, _pairButton());
    final saved = (await app.store.list()).single;
    expect((saved.id, saved.name, saved.agent!.token), ('o', 'Old', 'dm1.aaaaaaaa.new'));
    expect(find.byType(HomeScreen), findsOneWidget);
  });

  testWidgets('a phone removed while connected can be paired again from the banner', (tester) async {
    final first = FakeDaemon();
    final app = _App();
    await app.start(tester,
        saved: const [_old], daemons: [first.transport, FakeDaemon(pingStatus: 401).transport, FakeDaemon().transport]);
    await _tap(tester, find.text('Old'));
    await first.events.close();
    await tester.pumpAndSettle();
    expect(app.session.status, SessionStatus.failed);
    await _tap(tester, find.text('Pair again'));
    await tester.enterText(_field('Pairing code'), 'K7QM2XPA9TRC');
    await _tap(tester, _pairButton());
    expect(app.session.status, SessionStatus.connected);
    expect(find.byType(HomeScreen), findsOneWidget);
  });

  for (final (expected, title, yes) in [
    ('X', 'Server identity changed', 'Trust new identity'),
    (null, 'Is this your agent?', 'It is the same'),
  ]) {
    testWidgets('$title: only a yes is a yes', (tester) async {
      Object stranger() =>
          (FakeDaemon()..transport.throwOn('GET', '/_ping', ServerIdentityException('NEW', expected: expected))).transport;
      final app = _App();
      // Only a connection that was entered by hand gets the first-use question.
      final saved = _old.copyWith(
          agent: AgentCredentials(baseUri: _old.agent!.baseUri, token: 'shared', pinnedFingerprint: expected));
      await app.start(tester, saved: [saved], daemons: [stranger(), stranger(), FakeDaemon().transport]);
      await _tap(tester, find.text('Old'));
      expect(find.text(title), findsOneWidget);
      expect(find.text('SHA256:NEW'), findsOneWidget);
      await _tap(tester, find.text('Cancel'));
      expect(app.factory.builds, 1);
      expect((await app.store.list()).single.agent!.pinnedFingerprint, expected);
      await _tap(tester, find.text('Old'));
      await _tap(tester, find.text(yes));
      expect(app.factory.pinOverrides, [null, null, 'NEW']);
      expect((await app.store.list()).single.agent!.pinnedFingerprint, 'NEW');
      expect(find.byType(HomeScreen), findsOneWidget);
    });
  }

  testWidgets('the list shows what is not encrypted and what is read-only', (tester) async {
    final app = _App();
    await app.start(tester, saved: const [
      ConnectionProfile(id: '1', name: 'Plain', kind: ConnectionKind.agent,
          agent: AgentCredentials(baseUri: 'http://a:1', token: 't')),
      ConnectionProfile(id: '2', name: 'Watcher', kind: ConnectionKind.agent,
          agent: AgentCredentials(baseUri: 'https://a:1', token: 't', role: AgentRole.readonly)),
    ]);
    expect(find.text('Not encrypted'), findsOneWidget);
    expect(find.text('Read-only'), findsOneWidget);
  });

  testWidgets('editing keeps the identity, and the level as long as the token is the same', (tester) async {
    final app = _App();
    final watcher = _old.copyWith(agent: _old.agent!.copyWith(role: AgentRole.readonly));
    await app.start(tester, saved: [watcher]);
    Future<AgentCredentials> edit(String label, String text) async {
      await _tap(tester, find.byType(PopupMenuButton<ServerMenu>));
      await _tap(tester, find.text('Edit'));
      await tester.enterText(_field(label), text);
      await _tap(tester, find.text('Save'));
      return (await app.store.list()).single.agent!;
    }

    var a = await edit('Host / IP', 'other.lan');
    expect((a.baseUri, a.pinnedFingerprint, a.role), ('https://other.lan:9443', 'X', AgentRole.readonly));
    await _tap(tester, find.byType(PopupMenuButton<ServerMenu>));
    await _tap(tester, find.text('Edit'));
    await _tap(tester, find.byType(SwitchListTile));
    await _tap(tester, find.text('Save'));
    a = (await app.store.list()).single.agent!;
    expect(a.baseUri, startsWith('http:'));
    expect(a.pinnedFingerprint, 'X', reason: 'switching TLS off and on must not forget the agent');
    a = await edit('Token', 'another');
    expect((a.pinnedFingerprint, a.role, a.deviceId), ('X', AgentRole.full, null));
  });

  testWidgets('the port follows the switch until it was entered', (tester) async {
    final app = _App();
    await app.start(tester);
    await _tap(tester, find.byIcon(Icons.add));
    String port() => tester.widget<TextField>(_field('Port')).controller!.text;
    expect(port(), '8080');
    await _tap(tester, find.byType(SwitchListTile));
    expect(port(), '8443');
    await tester.enterText(_field('Port'), '9000');
    await _tap(tester, find.byType(SwitchListTile));
    expect(port(), '9000');
  });

  testWidgets('an agent that has no address to offer: the user is asked', (tester) async {
    final app = _App();
    await app.start(tester, daemons: [FakeDaemon().transport]);
    app.links.add('dockermobile://pair?v=1&c=K7QM2XPA9TRC&f=$_f');
    await tester.pumpAndSettle();
    expect(_field('Host / IP'), findsOneWidget);
    await tester.enterText(_field('Host / IP'), 'fd12::1');
    await _tap(tester, _pairButton());
    expect(app.requests.single.baseUri.toString(), 'https://[fd12::1]:8443');
  });
}
