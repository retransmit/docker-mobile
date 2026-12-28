import 'dart:convert';

import 'package:docker_mobile/src/lock/app_lock.dart';
import 'package:docker_mobile/src/phone/phone.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/storage/lock_store.dart';
import 'package:docker_mobile/src/ui/container_detail_screen.dart';
import 'package:docker_mobile/src/ui/file_view_screen.dart';
import 'package:docker_mobile/src/ui/files_screen.dart';
import 'package:docker_mobile/src/ui/update_screen.dart' show keepAwakeProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/files_daemon.dart';

void main() {
  late FakePhone phone;
  Future<FilesDaemon> pump(WidgetTester tester, {void Function(FilesDaemon d)? prepare, bool readOnly = false, double scale = 1, Size size = const Size(400, 900), Widget? screen}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    phone = FakePhone();
    final d = FilesDaemon()
      ..files.addAll({'/srv/conf': null, '/srv/conf/app.yml': utf8.encode('a: 1\n'), '/srv/zoo.txt': utf8.encode('hello'), '/srv/data.bin': [1, 0, 2]});
    prepare?.call(d);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        transportProvider.overrideWith((ref) => d),
        phoneProvider.overrideWithValue(phone),
        keepAwakeProvider.overrideWithValue((_) {}),
        lockStoreProvider.overrideWithValue(InMemoryLockStore()),
        if (readOnly) readOnlyProvider.overrideWithValue(true),
      ],
      child: MaterialApp(
        home: MediaQuery.withClampedTextScaling(
            minScaleFactor: scale, maxScaleFactor: scale, child: screen ?? const FilesScreen(containerId: 'c', containerName: 'web')),
      ),
    ));
    await tester.pumpAndSettle();
    return d;
  }

  List<String> shown(WidgetTester tester) => [
        for (final t in tester.widgetList<ListTile>(find.byType(ListTile)))
          if (t.title case Text(:final data?)) data,
      ];

  testWidgets('begins in the working folder; in, and back out step by step', (tester) async {
    await pump(tester);
    expect(shown(tester), ['conf', 'data.bin', 'zoo.txt']);
    expect(find.textContaining('Part of the container'), findsOneWidget);
    await tester.tap(find.text('conf'));
    await tester.pumpAndSettle();
    expect(shown(tester), ['app.yml']);
    expect(find.widgetWithText(TextField, '/srv/conf'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(shown(tester), ['conf', 'data.bin', 'zoo.txt']);
    await tester.tap(find.byTooltip('Up'));
    await tester.pumpAndSettle();
    expect(shown(tester), ['srv']);
  });

  testWidgets('says which folders stay', (tester) async {
    await pump(tester, prepare: (d) => d.mounts = [
          {'Type': 'volume', 'Source': '/v', 'Destination': '/srv', 'RW': true},
          {'Type': 'bind', 'Source': '/home/me/conf', 'Destination': '/srv/conf', 'RW': false},
        ]);
    expect(find.text('Stays: this is in a volume.'), findsOneWidget);
    await tester.tap(find.text('conf'));
    await tester.pumpAndSettle();
    expect(find.text('Stays: this is /home/me/conf on the server. Read-only.'), findsOneWidget);
    phone.toOpen[const PhoneFile(uri: 'u', name: 'x')] = [1];
    await tester.tap(find.byTooltip('Upload here'));
    await tester.pumpAndSettle();
    expect(find.textContaining('mounted read-only'), findsOneWidget);
  });

  testWidgets('shows a text, and says why not for others', (tester) async {
    await pump(tester);
    await tester.tap(find.text('zoo.txt'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('View'));
    await tester.pumpAndSettle();
    expect(find.text('hello'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('data.bin'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('View'));
    await tester.pumpAndSettle();
    expect(find.textContaining('not a text'), findsOneWidget);
  });

  testWidgets('downloads a file and a folder', (tester) async {
    await pump(tester);
    await tester.tap(find.text('zoo.txt'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Download'));
    await tester.pumpAndSettle();
    expect(phone.saved['content://zoo.txt'], utf8.encode('hello'));
    expect(find.text('Downloaded zoo.txt'), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    await tester.longPress(find.text('conf'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Download as an archive (.tar)'));
    await tester.pumpAndSettle();
    expect(phone.asked, 'conf.tar');
  });

  testWidgets('an upload asks before it replaces, and shows the new file', (tester) async {
    final d = await pump(tester);
    phone.toOpen.addAll({const PhoneFile(uri: '1', name: 'zoo.txt'): [7], const PhoneFile(uri: '2', name: 'new.txt'): [8]});
    await tester.tap(find.byTooltip('Upload here'));
    await tester.pumpAndSettle();
    expect(find.text('Replace zoo.txt?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(d.files['/srv/zoo.txt'], utf8.encode('hello'));
    await tester.tap(find.byTooltip('Upload here'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Replace'));
    await tester.pumpAndSettle();
    expect(d.files['/srv/zoo.txt'], [7]);
    expect(d.owner['/srv/zoo.txt'], '7:8 640');
    expect(d.owner['/srv/new.txt'], '0:0 644');
    expect(shown(tester), contains('new.txt'));
  });

  testWidgets('what is only in memory is listed but not copied', (tester) async {
    final d = await pump(tester, prepare: (d) => d.mounts = [{'Type': 'tmpfs', 'Source': '', 'Destination': '/srv', 'RW': true}]);
    expect(find.textContaining('In memory only'), findsOneWidget);
    await tester.tap(find.byTooltip('Upload here'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Docker cannot copy files there'), findsOneWidget);
    expect(d.calls.where((c) => c.path.endsWith('/archive')), isEmpty);
  });

  testWidgets('without stat a file keeps its owner all the same', (tester) async {
    final d = await pump(tester, prepare: (d) => d.noStat = true);
    phone.toOpen[const PhoneFile(uri: '1', name: 'zoo.txt')] = [7];
    await tester.tap(find.byTooltip('Upload here'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Replace'));
    await tester.pumpAndSettle();
    expect(d.placed, ['into']);
  });

  testWidgets('never puts a file in the place of a folder', (tester) async {
    final d = await pump(tester);
    phone.toOpen[const PhoneFile(uri: '1', name: 'conf')] = [7];
    await tester.tap(find.byTooltip('Upload here'));
    await tester.pumpAndSettle();
    expect(find.textContaining('a folder called conf'), findsOneWidget);
    expect(d.files['/srv/conf'], isNull);
    expect(d.calls.where((c) => c.method == 'PUT'), isEmpty);
  });

  testWidgets('without a shell or not running a path can still be typed', (tester) async {
    for (final prepare in <void Function(FilesDaemon)>[(d) => d.shell = false, (d) => d.running = false]) {
      await tester.pumpWidget(const SizedBox());
      await pump(tester, prepare: prepare);
      expect(find.textContaining('type it above'), findsOneWidget);
      expect(find.byTooltip('Upload here'), findsNothing);
      await tester.enterText(find.byType(TextField), '/srv/zoo.txt');
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pumpAndSettle();
      await tester.tap(find.text('View'));
      await tester.pumpAndSettle();
      expect(find.byType(FileViewScreen), findsOneWidget);
      expect(find.text('hello'), findsOneWidget);
    }
  });

  testWidgets('a typed path that is a file, or nothing', (tester) async {
    await pump(tester);
    Future<void> type(String path) async {
      await tester.enterText(find.byType(TextField), path);
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pumpAndSettle();
    }

    await type('/srv/zoo.txt');
    expect(find.text('Open the file'), findsOneWidget);
    await type('/nope');
    expect(find.text('There is nothing at this path.'), findsOneWidget);
  });

  testWidgets('a read-only phone is not offered files', (tester) async {
    await pump(tester, readOnly: true, screen: const ContainerDetailScreen(containerId: 'c', containerName: 'web'));
    expect(find.widgetWithText(ListTile, 'Networks'), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'Files'), findsNothing);
  });

  testWidgets('fits with large text on a narrow phone', (tester) async {
    await pump(tester, scale: 2, size: const Size(320, 640), prepare: (d) => d.files['/srv/${'long-name-' * 12}'] = [1]);
    await tester.tap(find.text('data.bin'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Download'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
