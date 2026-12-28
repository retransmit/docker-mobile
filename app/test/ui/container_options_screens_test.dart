import 'dart:convert';

import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/ui/container_detail_screen.dart';
import 'package:docker_mobile/src/ui/container_limits_screen.dart';
import 'package:docker_mobile/src/ui/container_networks_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/fake_transport.dart';

const _mb = 1024 * 1024;

class _Daemon extends FakeTransport {
  Map<String, dynamic> networks = {
    'shop': {'NetworkID': 'n-shop', 'IPAddress': '10.0.0.5', 'Aliases': ['www']},
    'back': {'NetworkID': 'n-back', 'IPAddress': '10.1.0.5'},
  };
  Map<String, dynamic> host = {'NetworkMode': 'shop', 'Memory': 64 * _mb, 'MemorySwap': 128 * _mb, 'NanoCpus': 0, 'RestartPolicy': {'Name': 'always'}};
  Map<String, String> labels = {};
  int memoryNow = 50 * _mb;

  _Daemon() {
    onGet('/containers/a/json', (_) => http.Response(jsonEncode({
          'Id': 'a', 'Name': '/web', 'Config': {'Image': 'nginx', 'Labels': labels}, 'HostConfig': host, //
          'State': {'Status': 'running', 'Running': true}, 'NetworkSettings': {'Networks': networks},
        }), 200));
    onGet('/networks', (_) => http.Response(jsonEncode([
          for (final n in ['shop', 'back', 'zoo', 'bridge']) {'Id': 'n-$n', 'Name': n, 'Driver': 'bridge', 'Scope': 'local'},
        ]), 200));
    onGet('/info', (_) => http.Response(jsonEncode({'MemTotal': 8000 * _mb, 'NCPU': 8}), 200));
    onStream(RegExp(r'/stats$'), (_) => Stream.value(utf8.encode('${jsonEncode({'memory_stats': {'usage': memoryNow, 'limit': 1}})}\n')));
    onPost(RegExp('.*'), (_) => http.Response('{}', 200));
  }
}

void main() {
  Future<_Daemon> pump(WidgetTester tester, Widget screen, {void Function(_Daemon d)? prepare, bool readOnly = false, double scale = 1, Size size = const Size(400, 1200)}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final d = _Daemon();
    prepare?.call(d);
    await tester.pumpWidget(ProviderScope(
      overrides: [transportProvider.overrideWith((ref) => d), if (readOnly) readOnlyProvider.overrideWithValue(true)],
      child: MaterialApp(home: MediaQuery.withClampedTextScaling(minScaleFactor: scale, maxScaleFactor: scale, child: screen)),
    ));
    await tester.pumpAndSettle();
    return d;
  }

  const networks = ContainerNetworksScreen(containerId: 'a', containerName: 'web');
  const limits = ContainerLimitsScreen(containerId: 'a', containerName: 'web');

  testWidgets('the page of a container leads to both', (tester) async {
    await pump(tester, const ContainerDetailScreen(containerId: 'a', containerName: 'web'));
    await tester.tap(find.widgetWithText(ListTile, 'Networks'));
    await tester.pumpAndSettle();
    expect(find.byType(ContainerNetworksScreen), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Limits and restart'));
    await tester.pumpAndSettle();
    expect(find.byType(ContainerLimitsScreen), findsOneWidget);
  });

  testWidgets('networks: shows them, disconnects after a question', (tester) async {
    final d = await pump(tester, networks);
    expect(find.text('10.0.0.5'), findsOneWidget);
    expect(find.text('Also called www'), findsOneWidget);
    await tester.tap(find.byTooltip('Disconnect from back'));
    await tester.pumpAndSettle();
    expect(find.textContaining('only network'), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(d.posts, isEmpty);
    await tester.tap(find.byTooltip('Disconnect from back'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Disconnect'));
    await tester.pumpAndSettle();
    expect(d.posts.single.path, '/networks/n-back/disconnect');
    expect(d.posts.single.body, {'Container': 'a'});
    expect(find.text('web: disconnected from back'), findsOneWidget);
  });

  testWidgets('networks: the last one gets a stronger question', (tester) async {
    await pump(tester, networks, prepare: (d) => d.networks.remove('back'));
    await tester.tap(find.byTooltip('Disconnect from shop'));
    await tester.pumpAndSettle();
    expect(find.textContaining('only network of web'), findsOneWidget);
  });

  testWidgets('networks: connects, with a name and an address only where Docker takes them', (tester) async {
    final d = await pump(tester, networks);
    Future<void> choose(String name) async {
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text(name).last);
      await tester.pumpAndSettle();
    }

    await tester.tap(find.text('Connect to a network'));
    await tester.pumpAndSettle();
    await choose('zoo');
    await tester.enterText(find.widgetWithText(TextField, 'Extra name in it (optional)'), 'cache');
    await tester.enterText(find.widgetWithText(TextField, 'Fixed address (optional)'), '10.9.0.9');
    await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
    await tester.pumpAndSettle();
    expect(d.posts.single.path, '/networks/n-zoo/connect');
    expect(d.posts.single.body, {'Container': 'a', 'EndpointConfig': {'Aliases': ['cache'], 'IPAMConfig': {'IPv4Address': '10.9.0.9'}}});

    await tester.tap(find.text('Connect to a network'));
    await tester.pumpAndSettle();
    await choose('bridge');
    expect(find.byType(TextField), findsNothing);
  });

  testWidgets('networks: says why not, and leaves the agent on its own', (tester) async {
    await pump(tester, networks, prepare: (d) => d.host = {'NetworkMode': 'container:x'});
    expect(find.textContaining('network of another one'), findsOneWidget);
    expect(find.text('Connect to a network'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await pump(tester, networks, prepare: (d) => d.labels = {'org.opencontainers.image.title': 'docker-mobile-agent', 'com.docker.compose.project': 'st'});
    expect(find.byIcon(Icons.link_off), findsNothing);
    expect(find.text('Connect to a network'), findsNothing);
    expect(find.textContaining('Change its networks on the server'), findsOneWidget);
    expect(find.textContaining('the stack "st"'), findsOneWidget);
  });

  testWidgets('limits: only what was changed is sent, after what has to be said', (tester) async {
    final d = await pump(tester, limits);
    expect(find.textContaining('Uses 50.0 MB now'), findsOneWidget);
    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();
    expect(find.text('Nothing was changed.'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'Memory in MB'), '32');
    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();
    expect(find.textContaining('may be killed'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Change'));
    await tester.pumpAndSettle();
    expect(d.posts.single.path, '/containers/a/update');
    expect(d.posts.single.body, {'Memory': 32 * _mb, 'MemorySwap': 96 * _mb});
    expect(find.text('web: changed'), findsOneWidget);
  });

  testWidgets('limits: what Docker could not do is told', (tester) async {
    await pump(tester, limits, prepare: (d) => d.onPost(RegExp('update'), (_) => http.Response('{"Warnings":["Limitation discarded."]}', 200)));
    await tester.enterText(find.widgetWithText(TextField, 'Processes'), '50');
    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();
    expect(find.text('Docker says: Limitation discarded.'), findsOneWidget);
  });

  testWidgets('limits: a first limit says that it stays', (tester) async {
    final d = await pump(tester, limits);
    await tester.enterText(find.widgetWithText(TextField, 'CPUs'), '1,5');
    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();
    expect(find.textContaining('cannot take a limit'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(d.posts, isEmpty);
  });

  testWidgets('limits: everything the server has, and a new restart policy', (tester) async {
    final d = await pump(tester, limits);
    await tester.tap(find.text('Everything the server has'));
    await tester.tap(find.text('Always'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('After an error').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'At most this many tries'), '3');
    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();
    expect(d.posts.single.body, {'Memory': 8000 * _mb, 'MemorySwap': 8064 * _mb, 'RestartPolicy': {'Name': 'on-failure', 'MaximumRetryCount': 3}});
  });

  testWidgets('limits: what is no number or too much is told, not sent', (tester) async {
    final d = await pump(tester, limits);
    for (final (field, text, why) in const [('CPUs', '99', '8 CPUs'), ('CPUs', 'x', 'has to be a number'), ('Memory in MB', '2', '6 MB')]) {
      await tester.enterText(find.widgetWithText(TextField, field), text);
      await tester.tap(find.text('Change'));
      await tester.pumpAndSettle();
      expect(find.textContaining(why), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, field), '');
    }
    expect(d.posts, isEmpty);
  });

  testWidgets('a read-only phone sees both and changes nothing', (tester) async {
    var d = await pump(tester, networks, readOnly: true);
    await tester.tap(find.byIcon(Icons.link_off).first, warnIfMissed: false);
    await tester.tap(find.text('Connect to a network'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(d.posts, isEmpty);
    await tester.pumpWidget(const SizedBox());
    d = await pump(tester, limits, readOnly: true);
    expect(tester.widget<TextField>(find.widgetWithText(TextField, 'Memory in MB')).enabled, isFalse);
    await tester.tap(find.text('Change'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(d.posts, isEmpty);
  });

  testWidgets('both fit with large text on a narrow phone', (tester) async {
    await pump(tester, networks, scale: 2, size: const Size(320, 640));
    await tester.tap(find.text('Connect to a network'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await pump(tester, limits, scale: 2, size: const Size(320, 640));
    expect(tester.takeException(), isNull);
  });
}
