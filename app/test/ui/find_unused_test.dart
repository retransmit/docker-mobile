import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/ui/images_screen.dart';
import 'package:docker_mobile/src/ui/networks_screen.dart';
import 'package:docker_mobile/src/ui/volumes_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/fake_transport.dart';

const _untagged = '<none> (cccccccccccc)';

FakeTransport _daemon({bool containers = true}) {
  final id = {for (final c in ['a', 'b', 'c']) c: 'sha256:${c * 64}'};
  final t = FakeTransport()
    ..onGet('/images/json', (_) => jsonResponse([
          {'Id': id['c'], 'RepoTags': ['<none>:<none>'], 'Size': 1},
          {'Id': id['b'], 'RepoTags': ['redis:7', 'cache:latest'], 'Size': 1},
          {'Id': id['a'], 'RepoTags': ['Nginx:1'], 'Size': 1},
        ]))
    ..onGet('/volumes', (_) => jsonResponse({
          'Volumes': [
            {'Name': 'old', 'Driver': 'local'},
            {'Name': 'Data', 'Driver': 'local'},
          ],
        }))
    ..onGet('/networks', (_) => jsonResponse([
          {'Id': 'n3', 'Name': 'web', 'Driver': 'macvlan', 'Scope': 'local'},
          {'Id': 'n2', 'Name': 'left', 'Driver': 'bridge', 'Scope': 'local'},
          {'Id': 'n1', 'Name': 'bridge', 'Driver': 'bridge', 'Scope': 'local'},
        ]));
  if (containers) {
    t.onGet('/containers/json', (_) => jsonResponse([
          {
            'Id': 'x',
            'ImageID': id['a'],
            'State': 'exited',
            'Mounts': [{'Type': 'volume', 'Name': 'Data'}],
            'NetworkSettings': {'Networks': {'web': {'NetworkID': 'n3'}}},
          },
        ]));
  } else {
    t.onGet('/containers/json', (_) => http.Response('{"message":"no"}', 500));
  }
  return t;
}

Future<void> _pump(WidgetTester tester, Widget screen, FakeTransport t) async {
  await tester.pumpWidget(ProviderScope(
    overrides: [transportProvider.overrideWith((ref) => t)],
    child: MaterialApp(home: screen),
  ));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String text) async {
  await tester.tap(find.text(text));
  await tester.pumpAndSettle();
}

void main() {
  for (final (what, screen, order, used, unused, search, found) in const [
    ('images', ImagesScreen(), ['Nginx:1', 'redis:7', _untagged], ['Nginx:1'], ['redis:7', _untagged], 'CACHE', 'redis:7'),
    ('volumes', VolumesScreen(), ['Data', 'old'], ['Data'], ['old'], 'dat', 'Data'),
    ('networks', NetworksScreen(), ['bridge', 'left', 'web'], ['web'], ['left'], 'MACV', 'web'),
  ]) {
    // In rows only: a network's driver chip can read like a network's name.
    Finder row(String name) => find.byWidgetPredicate((w) =>
        w is ListTile && switch (w.title) { Text(:final data) => data == name, final t => (t as dynamic).text == name });

    group(what, () {
      testWidgets('are in order, and the unused ones say so', (tester) async {
        await _pump(tester, screen, _daemon());
        final tops = [for (final n in order) tester.getTopLeft(row(n)).dy];
        expect(tops, [...tops]..sort());
        expect(find.text('unused'), findsNWidgets(unused.length));
        for (final n in unused) {
          expect(find.descendant(of: row(n), matching: find.text('unused')), findsOneWidget);
        }
      });

      testWidgets('the chips In use and Unused', (tester) async {
        await _pump(tester, screen, _daemon());
        expect(find.text('All ${order.length}'), findsOneWidget);
        for (final (chip, names) in [('In use ${used.length}', used), ('Unused ${unused.length}', unused)]) {
          await _tap(tester, chip);
          for (final n in order) {
            expect(row(n), names.contains(n) ? findsOneWidget : findsNothing, reason: '$chip: $n');
          }
        }
      });

      testWidgets('the search', (tester) async {
        await _pump(tester, screen, _daemon());
        await tester.tap(find.byTooltip('Search'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), search);
        await tester.pumpAndSettle();
        for (final n in order) {
          expect(row(n), n == found ? findsOneWidget : findsNothing, reason: n);
        }
        await tester.enterText(find.byType(TextField), 'nowhere');
        await tester.pumpAndSettle();
        expect(find.text('Nothing matches'), findsOneWidget);
      });

      testWidgets('without the container list nothing is called unused', (tester) async {
        await _pump(tester, screen, _daemon(containers: false));
        expect(find.text('unused'), findsNothing);
        expect(tester.widgetList<ChoiceChip>(find.byType(ChoiceChip)).map((c) => c.onSelected != null), [true, false, false]);
        expect(row(order.first), findsOneWidget);
      });

      testWidgets('losing the container list goes back to all of them', (tester) async {
        final t = _daemon();
        await _pump(tester, screen, t);
        await _tap(tester, 'Unused ${unused.length}');
        t.onGet('/containers/json', (_) => http.Response('{"message":"no"}', 500));
        ProviderScope.containerOf(tester.element(find.byWidget(screen))).invalidate(containersProvider);
        await tester.pumpAndSettle();
        for (final n in order) {
          expect(row(n), findsOneWidget, reason: n);
        }
        expect(tester.widget<ChoiceChip>(find.byType(ChoiceChip).first).selected, isTrue);
      });
    });
  }

  testWidgets('an image is found by its id', (tester) async {
    await _pump(tester, const ImagesScreen(), _daemon());
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'bbbb');
    await tester.pumpAndSettle();
    expect(find.byType(ListTile), findsOneWidget);
    expect(find.text('redis:7'), findsOneWidget);
  });

  for (final (what, screen) in const [('images', ImagesScreen()), ('volumes', VolumesScreen()), ('networks', NetworksScreen())]) {
    testWidgets('refreshing the $what also reads again who uses them', (tester) async {
      final t = _daemon(containers: false);
      await _pump(tester, screen, t);
      bool usable() => tester.widgetList<ChoiceChip>(find.byType(ChoiceChip)).last.onSelected != null;
      expect(usable(), isFalse);
      t.onGet('/containers/json', (_) => jsonResponse([]));
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pumpAndSettle();
      expect(usable(), isTrue);
      t.onGet('/containers/json', (_) => http.Response('{"message":"no"}', 500));
      await tester.fling(find.byType(ListTile).first, const Offset(0, 400), 1000);
      await tester.pumpAndSettle();
      expect(usable(), isFalse);
    });
  }
}
