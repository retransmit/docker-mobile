import 'dart:async';

import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/container_actions.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_transport.dart';
import '../support/stub_session.dart';

void main() {
  late StubSession session;
  late ProviderContainer container;
  setUp(() {
    session = StubSession(SessionState(status: SessionStatus.connected, transport: FakeTransport(), sessionId: 1));
    container = ProviderContainer(overrides: [sessionProvider.overrideWith((ref) => session)]);
    addTearDown(container.dispose);
    container.listen(containerActionsProvider, (_, _) {});
  });
  Map<String, List<String>> doing() => container.read(containerActionsProvider);
  ContainerActions actions() => container.read(containerActionsProvider.notifier);

  test('an action is under way until it is done, the latest last', () async {
    final stop = Completer<void>(), kill = Completer<void>();
    final a = actions().run('a', 'Stopping...', () => stop.future);
    final b = actions().run('a', 'Killing...', () => kill.future);
    expect(doing(), {'a': ['Stopping...', 'Killing...']});
    kill.complete();
    await b;
    expect(doing(), {'a': ['Stopping...']});
    stop.complete();
    await a;
    expect(doing(), isEmpty);
  });

  test('a failure is passed on and ends the action', () async {
    await expectLater(actions().run('a', 'Stopping...', () async => throw StateError('gone')), throwsStateError);
    expect(doing(), isEmpty);
  });

  test('a reconnect keeps what is under way, a new connection starts with nothing', () async {
    final stop = Completer<void>();
    final running = actions().run('a', 'Stopping...', () => stop.future);
    session.setState(session.state.copyWith(status: SessionStatus.reconnecting, attempt: 1));
    session.setState(session.state.copyWith(status: SessionStatus.connected, transport: FakeTransport()));
    await container.pump();
    expect(doing(), {'a': ['Stopping...']});
    session.setState(SessionState(status: SessionStatus.connected, transport: FakeTransport(), sessionId: 2));
    await container.pump();
    expect(doing(), isEmpty);
    stop.complete(); // the old one ends late and must not touch the new connection
    await running;
    expect(doing(), isEmpty);
  });

  test('what looks like the agent', () {
    for (final image in [
      'ghcr.io/retransmit/docker-mobile-agent:latest',
      'docker-mobile-agent',
      'x/docker-mobile-agent@sha256:ab',
      'localhost:5000/docker-mobile-agent:1@sha256:ab',
    ]) {
      expect(looksLikeAgent(image), isTrue, reason: image);
    }
    for (final image in ['docker-mobile-agent-tools', 'docker-mobile-agent/web', 'nginx:docker-mobile-agent', '']) {
      expect(looksLikeAgent(image), isFalse, reason: image);
    }
  });
}
