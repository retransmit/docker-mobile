import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/ui/container_detail_screen.dart';
import 'package:docker_mobile/src/ui/containers_screen.dart';
import 'package:docker_mobile/src/ui/home_screen.dart';
import 'package:docker_mobile/src/ui/image_detail_screen.dart';
import 'package:docker_mobile/src/ui/images_screen.dart';
import 'package:docker_mobile/src/ui/network_detail_screen.dart';
import 'package:docker_mobile/src/ui/networks_screen.dart';
import 'package:docker_mobile/src/ui/system_screen.dart';
import 'package:docker_mobile/src/ui/volume_detail_screen.dart';
import 'package:docker_mobile/src/ui/volumes_screen.dart';
import 'package:docker_mobile/src/ui/widgets/write_gate.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/fake_transport.dart';
import '../support/stub_session.dart';

FakeTransport _daemon({String state = 'running'}) => FakeTransport()
  ..onGet(RegExp(r'json$|networks$|volumes$'), (_) => http.Response('[]', 200))
  ..onGet(RegExp(r'/(info|version|system/df)$'), (_) => http.Response('{}', 200))
  ..onGet(RegExp(r'/volumes$'), (_) => http.Response('{"Volumes":[]}', 200))
  ..onGet(RegExp(r'/containers/a/json$'), (_) => http.Response(
      '{"Id":"a","Name":"/web","Config":{"Image":"nginx"},"State":{"Status":"$state","Running":${state != 'exited'},"Paused":${state == 'paused'}}}', 200))
  ..onGet(RegExp(r'/images/i/json$'), (_) => http.Response('{"Id":"i","RepoTags":["nginx:1"],"Size":1}', 200))
  ..onGet(RegExp(r'/images/i/history$'), (_) => http.Response('[]', 200))
  ..onGet(RegExp(r'/networks/n$'), (_) => http.Response('{"Id":"n","Name":"net","Driver":"bridge","Scope":"local"}', 200))
  ..onGet(RegExp(r'/volumes/v$'), (_) => http.Response('{"Name":"v","Driver":"local","Mountpoint":"/x","Scope":"local"}', 200));

Future<void> _pump(WidgetTester tester, Widget screen, FakeTransport transport, AgentRole role) async {
  tester.view.physicalSize = const Size(1200, 3000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    key: UniqueKey(),
    overrides: [
      sessionProvider.overrideWith((ref) => StubSession(
          SessionState(status: SessionStatus.connected, transport: transport, apiVersion: '1.45', role: role))),
    ],
    child: MaterialApp(home: screen),
  ));
  await tester.pumpAndSettle();
}

const _container = ContainerDetailScreen(containerId: 'a', containerName: 'web');
const _image = ImageDetailScreen(imageId: 'i', title: 'nginx:1');

void main() {
  Finder tip(String t) => find.byTooltip(t);
  final actions = <(String, Widget, String, List<Finder>)>[
    ('containers', const ContainersScreen(), 'running', [tip('Create container')]),
    ('a running container', _container, 'running',
        ['Exec', 'Stop', 'Restart', 'Pause', 'Kill', 'Rename', 'Remove'].map(find.text).toList()),
    ('a paused container', _container, 'paused', [find.text('Unpause')]),
    ('a stopped container', _container, 'exited', [find.text('Start')]),
    ('the daemon', const SystemScreen(), 'running', [find.textContaining('prune')]),
    ('images', const ImagesScreen(), 'running', [tip('Pull'), tip('Prune')]),
    ('an image', _image, 'running', ['Run', 'Tag', 'Remove'].map(find.text).toList()),
    ('networks', const NetworksScreen(), 'running', [tip('Create'), tip('Prune')]),
    ('a network', const NetworkDetailScreen(networkId: 'n', title: 'net'), 'running', [find.text('Remove')]),
    ('volumes', const VolumesScreen(), 'running', [tip('Create'), tip('Prune')]),
    ('a volume', const VolumeDetailScreen(volumeName: 'v'), 'running', [find.text('Remove')]),
  ];

  for (final (what, screen, state, finders) in actions) {
    testWidgets('with read-only access nothing on $what can be changed', (tester) async {
      final transport = _daemon(state: state);
      for (final f in finders) {
        await _pump(tester, screen, transport, AgentRole.readonly);
        expect(f, findsOneWidget);
        await tester.tap(f, warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(find.text(WriteGate.message), findsOneWidget, reason: '$f');
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.byWidget(screen), findsOneWidget, reason: 'nothing opened by $f');
      }
      expect(transport.calls.where((c) => c.method != 'GET'), isEmpty);
    });

    testWidgets('with full access $what is as before', (tester) async {
      await _pump(tester, screen, _daemon(state: state), AgentRole.full);
      for (final f in finders) {
        expect(f, findsOneWidget);
        expect(f.hitTestable(), findsOneWidget);
      }
    });
  }

  testWidgets('logs and stats stay open to a read-only phone', (tester) async {
    await _pump(tester, _container, _daemon(), AgentRole.readonly);
    expect(find.text('Logs').hitTestable(), findsOneWidget);
    expect(find.text('Stats').hitTestable(), findsOneWidget);
  });

  testWidgets('Home says that the access is read-only', (tester) async {
    await _pump(tester, const HomeScreen(), _daemon(), AgentRole.readonly);
    expect(find.text('Read-only'), findsOneWidget);
    await _pump(tester, const HomeScreen(), _daemon(), AgentRole.full);
    expect(find.text('Read-only'), findsNothing);
  });
}
