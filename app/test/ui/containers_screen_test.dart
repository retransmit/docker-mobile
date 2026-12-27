import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:docker_mobile/src/api/docker_api_client.dart';
import 'package:docker_mobile/src/api/models/container_detail.dart';
import 'package:docker_mobile/src/api/models/docker_container.dart';
import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/storage/profile_store.dart';
import 'package:docker_mobile/src/transport/timeouts.dart';
import 'package:docker_mobile/src/ui/containers_screen.dart';
import 'package:docker_mobile/src/ui/home_screen.dart';
import 'package:docker_mobile/src/ui/widgets/error_view.dart';
import 'package:docker_mobile/src/ui/widgets/resource_widgets.dart';
import 'package:docker_mobile/src/ui/widgets/skeletons.dart';

import '../support/fake_session.dart';
import '../support/fake_transport.dart';
import '../support/stub_session.dart';

void main() {
  testWidgets('renders container names from the provider', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          containersProvider.overrideWith((ref) async => const [
                DockerContainer(id: 'a', names: ['/web'], image: 'nginx', state: 'running', status: 'Up'),
                DockerContainer(id: 'b', names: ['/db'], image: 'postgres', state: 'exited', status: 'Exited'),
              ]),
        ],
        child: const MaterialApp(home: ContainersScreen()),
      ),
    );
    // Let the FutureProvider resolve.
    await tester.pumpAndSettle();

    expect(find.text('web'), findsOneWidget);
    expect(find.text('db'), findsOneWidget);
    expect(find.textContaining('nginx'), findsOneWidget);
    // New card-row structure: image as monospace, state as a status pill.
    expect(find.byType(MonoText), findsNWidgets(2));
    expect(find.byType(StatusPill), findsNWidgets(2));
    expect(find.text('running'), findsOneWidget);
    expect(find.text('exited'), findsOneWidget);
  });

  testWidgets('renders an error message when loading fails', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          containersProvider.overrideWith(
            (ref) async => throw DockerError.fromResponse(401, 'unauthorized'),
          ),
        ],
        child: const MaterialApp(home: ContainersScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(ErrorView), findsOneWidget);
    expect(find.text('Not authorized'), findsOneWidget);
    expect(find.text('unauthorized'), findsOneWidget);
    expect(find.byType(ListTile), findsNothing);
  });

  testWidgets('shows a skeleton while loading', (tester) async {
    final completer = Completer<List<DockerContainer>>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          containersProvider.overrideWith((ref) => completer.future),
        ],
        child: const MaterialApp(home: ContainersScreen()),
      ),
    );
    // The shimmer animates forever; pump a fixed duration rather than settling.
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byType(SkeletonList), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    completer.complete(const []);
    await tester.pumpAndSettle();
  });

  testWidgets('Retry re-runs the provider and shows data on success', (tester) async {
    var calls = 0;
    await tester.pumpWidget(ProviderScope(
      overrides: [
        containersProvider.overrideWith((ref) async {
          calls++;
          if (calls == 1) throw DockerError.fromResponse(500, '{"message":"boom"}');
          return const [DockerContainer(id: 'a', names: ['/web'], image: 'nginx', state: 'running', status: 'Up')];
        }),
      ],
      child: const MaterialApp(home: ContainersScreen()),
    ));
    await tester.pumpAndSettle();
    expect(find.byType(ErrorView), findsOneWidget);
    expect(find.text('boom'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(find.byType(ErrorView), findsNothing);
    expect(find.text('web'), findsOneWidget);
  });

  testWidgets('Retry keeps retrying on repeated failure', (tester) async {
    var calls = 0;
    await tester.pumpWidget(ProviderScope(
      overrides: [
        containersProvider.overrideWith((ref) async {
          calls++;
          throw const DockerError(DockerErrorKind.network, 'down');
        }),
      ],
      child: const MaterialApp(home: ContainersScreen()),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(calls, 3);
    expect(find.byType(ErrorView), findsOneWidget);
    expect(find.byIcon(Icons.wifi_off), findsOneWidget);
  });

  testWidgets('Retry shows progress while the refetch is pending', (tester) async {
    var calls = 0;
    await tester.pumpWidget(ProviderScope(
      overrides: [
        containersProvider.overrideWith((ref) async {
          calls++;
          if (calls == 1) throw const DockerError(DockerErrorKind.network, 'down');
          return Completer<List<DockerContainer>>().future;
        }),
      ],
      child: const MaterialApp(home: ContainersScreen()),
    ));
    await tester.pumpAndSettle();
    expect(find.byType(ErrorView), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.tap(find.text('Retry'));
    // The indicator animates forever, so pump one frame rather than settling.
    await tester.pump();
    expect(calls, 2);
    expect(
      find.descendant(of: find.byType(ErrorView), matching: find.byType(CircularProgressIndicator)),
      findsOneWidget,
    );
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
  });

  testWidgets('a failed pull-to-refresh from the data state shows the error view without an unhandled error',
      (tester) async {
    var calls = 0;
    await tester.pumpWidget(ProviderScope(
      overrides: [
        containersProvider.overrideWith((ref) async {
          calls++;
          if (calls == 1) {
            return const [DockerContainer(id: 'a', names: ['/web'], image: 'nginx', state: 'running', status: 'Up')];
          }
          throw const DockerError(DockerErrorKind.network, 'down');
        }),
      ],
      child: const MaterialApp(home: ContainersScreen()),
    ));
    await tester.pumpAndSettle();
    expect(find.text('web'), findsOneWidget);

    await tester.fling(find.byType(ListView).first, const Offset(0, 300), 1000);
    await tester.pumpAndSettle();

    expect(calls, 2);
    expect(tester.takeException(), isNull);
    expect(find.byType(ErrorView), findsOneWidget);
  });

  testWidgets('a reconnect keeps the list on screen', (tester) async {
    final d1 = FakeDaemon(), d2 = FakeDaemon();
    d1.transport.onGet(
      RegExp(r'/containers/json$'),
      (_) => http.Response('[{"Id":"a","Names":["/web"],"Image":"nginx","State":"running","Status":"Up"}]', 200),
    );
    d2.transport.hangOn('GET', RegExp(r'/containers/json$'));
    late ProviderContainer container;
    await tester.pumpWidget(ProviderScope(
      overrides: [
        transportFactoryProvider.overrideWithValue(FakeTransportFactory([d1.transport, d2.transport])),
        reconnectPolicyProvider.overrideWithValue(immediatePolicy()),
        lifecycleSourceProvider.overrideWithValue(ManualLifecycleSource()),
        profileStoreProvider.overrideWithValue(InMemoryProfileStore()),
      ],
      child: MaterialApp(
        home: Builder(builder: (ctx) {
          container = ProviderScope.containerOf(ctx);
          return const ContainersScreen();
        }),
      ),
    ));
    await container.read(sessionProvider.notifier).connect(const ConnectionProfile(
        id: '1', name: 'A', kind: ConnectionKind.agent, agent: AgentCredentials(baseUri: 'http://h:1', token: 't')));
    await tester.pumpAndSettle();
    expect(find.text('web'), findsOneWidget);

    // The events stream breaks and the session reconnects through the second daemon.
    d1.events.addError(const DockerError(DockerErrorKind.network, 'reset'));
    await tester.pump(const Duration(milliseconds: 50));
    // Long enough for a switch to the skeleton to finish, had one started.
    await tester.pump(const Duration(milliseconds: 400));
    expect(container.read(transportProvider), same(d2.transport));
    expect(d2.transport.calls.where((c) => c.path.endsWith('/containers/json')), hasLength(1)); // refetch in flight
    expect(find.byType(SkeletonList), findsNothing);
    expect(find.text('web'), findsOneWidget);

    // The refetch never answers: let it time out so that no timer outlives the test.
    await tester.pump(kRequestTimeout);
  });

  DockerContainer make(String name, {String state = 'running', String status = 'Up 1 day', String stack = '',
          ContainerHealth health = ContainerHealth.none, List<PortMapping> ports = const []}) =>
      DockerContainer(id: 'id-$name', names: ['/$name'], image: 'img/$name', state: state, status: status,
          labels: {'com.docker.compose.project': stack}, health: health, ports: ports);

  final many = [
    make('emby', stack: 'media', ports: const [PortMapping(publicPort: 8097, privatePort: 8096, type: 'tcp')]),
    make('sonarr', stack: 'media', health: ContainerHealth.starting),
    make('web', state: 'exited', status: 'Exited (0) 1 day ago'),
    make('job', state: 'exited', status: 'Exited (3) 1 day ago'),
    make('sick', health: ContainerHealth.unhealthy),
  ];

  Future<void> pumpList(WidgetTester tester, List<DockerContainer> list, {double scale = 1}) async {
    tester.view.physicalSize = const Size(400, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [containersProvider.overrideWith((ref) async => list)],
      child: MaterialApp(
        home: Builder(builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
              child: const ContainersScreen(),
            )),
      ),
    ));
    await tester.pumpAndSettle();
  }

  double top(WidgetTester tester, String text) => tester.getTopLeft(find.text(text)).dy;

  testWidgets('problems first, then stacks and containers by name, with ports and health', (tester) async {
    await pumpList(tester, many);
    expect(find.text('Needs attention (2)'), findsOneWidget);
    final order = ['Needs attention (2)', 'job', 'sick', 'media', 'emby', 'sonarr', 'web'].map((t) => top(tester, t)).toList();
    expect(order, [...order]..sort());
    expect(find.text('2 of 2 running'), findsOneWidget);
    expect(find.text('8097:8096'), findsOneWidget);
    expect(find.text('unhealthy'), findsOneWidget);
    expect(find.text('starting'), findsOneWidget);
    expect(find.text('running'), findsOneWidget); // emby only
  });

  testWidgets('a stack counts what needs attention', (tester) async {
    await pumpList(tester, [
      make('a', stack: 's'),
      make('b', stack: 's', state: 'exited', status: 'Exited (1) 1 day ago'),
    ]);
    expect(find.text('1 of 2 running, 1 needs attention'), findsOneWidget);
  });

  testWidgets('touching a stack folds it and touching it again brings it back', (tester) async {
    await pumpList(tester, many);
    await tester.tap(find.text('media'));
    await tester.pumpAndSettle();
    expect(find.text('emby'), findsNothing);
    expect(find.text('web'), findsOneWidget);
    await tester.tap(find.text('media'));
    await tester.pumpAndSettle();
    expect(find.text('emby'), findsOneWidget);
  });

  for (final (chip, names) in const [
    ('Running 3', ['emby', 'sonarr', 'sick']),
    ('Stopped 2', ['web', 'job']),
    ('Problems 2', ['job', 'sick']),
  ]) {
    testWidgets('the chip $chip', (tester) async {
      await pumpList(tester, many);
      await tester.ensureVisible(find.text(chip));
      await tester.tap(find.text(chip));
      await tester.pumpAndSettle();
      for (final c in many) {
        expect(find.text(c.name), names.contains(c.name) ? findsOneWidget : findsNothing, reason: c.name);
      }
    });
  }

  testWidgets('search and chip together, and the way back when nothing matches', (tester) async {
    await pumpList(tester, many);
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'EMB');
    await tester.pumpAndSettle();
    expect(find.text('emby'), findsOneWidget);
    expect(find.text('web'), findsNothing);
    expect(find.text('All 1'), findsOneWidget);
    await tester.tap(find.text('Stopped 0'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Clear search and filter'));
    await tester.pumpAndSettle();
    expect(find.text('emby'), findsOneWidget);
    expect(find.text('web'), findsOneWidget);
  });

  testWidgets('nothing overflows at 200 percent text', (tester) async {
    await pumpList(tester, [
      ...many,
      make('a-very-long-container-name-that-does-not-fit-in-one-line', health: ContainerHealth.unhealthy, ports: const [
        PortMapping(publicPort: 51413, privatePort: 51413, type: 'udp'),
        PortMapping(publicPort: 51414, privatePort: 51414, type: 'udp'),
        PortMapping(publicPort: 51415, privatePort: 51415, type: 'udp'),
        PortMapping(publicPort: 51416, privatePort: 51416, type: 'udp'),
      ]),
    ], scale: 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a folded stack and the search are still there after another tab', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        transportProvider.overrideWith((ref) => FakeTransport()
          ..onGet(RegExp(r'.*'), (_) => http.Response('{}', 200))
          ..onGet(RegExp(r'json$|networks$'), (_) => http.Response('[]', 200))),
        containersProvider.overrideWith((ref) async => many),
      ],
      child: const MaterialApp(home: HomeScreen()),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('media'));
    await tester.tap(find.byIcon(Icons.layers));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.inventory));
    await tester.pumpAndSettle();
    expect(find.text('media'), findsOneWidget);
    expect(find.text('emby'), findsNothing);
  });

  group('the list is read again every minute', () {
    late int reads;
    late StubSession session;

    Future<void> pumpActive(WidgetTester tester, {bool active = true}) async {
      reads = 0;
      session = StubSession(SessionState(status: SessionStatus.connected, transport: FakeTransport(), sessionId: 1));
      await tester.pumpWidget(ProviderScope(
        overrides: [
          sessionProvider.overrideWith((ref) => session),
          containersProvider.overrideWith((ref) async {
            reads++;
            return many;
          }),
        ],
        child: MaterialApp(home: ContainersScreen(active: active)),
      ));
      await tester.pumpAndSettle();
      expect(reads, 1);
    }

    testWidgets('while it is in front', (tester) async {
      await pumpActive(tester);
      await tester.pump(const Duration(seconds: 55));
      expect(reads, 1);
      await tester.pump(const Duration(seconds: 6));
      expect(reads, 2);
      await tester.pump(const Duration(seconds: 60));
      expect(reads, 3);
    });

    testWidgets('not in another tab', (tester) async {
      await pumpActive(tester, active: false);
      await tester.pump(const Duration(seconds: 130));
      expect(reads, 1);
    });

    testWidgets('not in the background or while reconnecting', (tester) async {
      await pumpActive(tester);
      session.setState(session.state.copyWith(foreground: false));
      await tester.pump(const Duration(seconds: 61));
      session.setState(session.state.copyWith(foreground: true, status: SessionStatus.reconnecting));
      await tester.pump(const Duration(seconds: 60));
      expect(reads, 1);
      session.setState(session.state.copyWith(status: SessionStatus.connected));
      await tester.pump(const Duration(seconds: 60));
      expect(reads, 2);
    });

    testWidgets('not under another screen', (tester) async {
      await pumpActive(tester);
      Navigator.of(tester.element(find.byType(ContainersScreen)))
          .push(MaterialPageRoute<void>(builder: (_) => const Text('on top')));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 125));
      expect(reads, 1);
    });
  });

  testWidgets('a refresh nobody asked for that fails keeps the list and says so', (tester) async {
    var reads = 0;
    final session = StubSession(SessionState(status: SessionStatus.connected, transport: FakeTransport(), sessionId: 1));
    await tester.pumpWidget(ProviderScope(
      overrides: [
        sessionProvider.overrideWith((ref) => session),
        containersProvider.overrideWith((ref) async {
          if (++reads > 1 && reads < 4) throw const DockerError(DockerErrorKind.network, 'down');
          return many;
        }),
      ],
      child: const MaterialApp(home: ContainersScreen()),
    ));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 61));
    await tester.pumpAndSettle();
    expect(reads, 2);
    expect(find.byType(ErrorView), findsNothing);
    expect(find.text('emby'), findsOneWidget);
    expect(find.text('Could not refresh the list'), findsOneWidget);

    await tester.tap(find.byTooltip('Refresh')); // asked for: the error is the answer
    await tester.pumpAndSettle();
    expect(find.byType(ErrorView), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('emby'), findsOneWidget);
    expect(find.text('Could not refresh the list'), findsNothing);
  });
}
