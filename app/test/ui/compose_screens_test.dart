import 'package:docker_mobile/src/session/session_state.dart';
import 'package:docker_mobile/src/state/compose_notifier.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/storage/credential_store.dart';
import 'package:docker_mobile/src/storage/profile_store.dart';
import 'package:docker_mobile/src/state/server_status.dart';
import 'package:docker_mobile/src/storage/last_seen_store.dart';
import 'package:docker_mobile/src/ui/compose_review_screen.dart';
import 'package:docker_mobile/src/ui/compose_text_screen.dart';
import 'package:docker_mobile/src/ui/containers_screen.dart';
import 'package:docker_mobile/src/ui/update_screen.dart' show keepAwakeProvider;
import 'package:docker_mobile/src/ui/widgets/write_gate.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/compose_daemon.dart';
import '../support/stub_session.dart';

const _simple = 'services:\n  web:\n    image: web:1\n    ports: ["8080:80"]\n    environment: {PASSWORD: hush}\n';

Finder _field(String label) => find.widgetWithText(TextField, label);

class _App {
  final daemon = ComposeDaemon();
  final awake = <bool>[];
  late final StubSession session;

  Future<void> pump(WidgetTester tester, {AgentRole role = AgentRole.full, double textScale = 1, Size size = const Size(400, 1600)}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    session = StubSession(SessionState(
      status: SessionStatus.connected,
      sessionId: 1,
      role: role,
      transport: daemon,
      profile: ConnectionProfile(
          id: 'p', name: 'home', kind: ConnectionKind.agent, agent: AgentCredentials(baseUri: 'https://h:1', token: 't', role: role)),
    ));
    await tester.pumpWidget(ProviderScope(
      overrides: [
        sessionProvider.overrideWith((ref) => session),
        lastSeenStoreProvider.overrideWithValue(InMemoryLastSeenStore()),
        keepAwakeProvider.overrideWithValue(awake.add),
        composeProvider.overrideWith((ref) => ComposeNotifier(
              connected: () async => ref.read(dockerClientProvider),
              pause: (_) async {},
              changed: () => ref.container.invalidate(containersProvider),
            )),
      ],
      child: MaterialApp(
        home: MediaQuery.withClampedTextScaling(minScaleFactor: textScale, maxScaleFactor: textScale, child: const ContainersScreen()),
      ),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> open(WidgetTester tester) async {
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('From a Compose file'));
    await tester.pumpAndSettle();
  }

  Future<void> write(WidgetTester tester, String text) async {
    await tester.enterText(_field('Compose file'), text);
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> tap(WidgetTester tester, String text) async {
    await tester.ensureVisible(find.text(text).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text(text).last);
    await tester.pumpAndSettle();
  }
}

void main() {
  testWidgets('from the text to a running stack', (tester) async {
    final app = _App();
    await app.pump(tester);
    await app.open(tester);
    await app.write(tester, _simple);
    expect(find.text('Variables'), findsNothing);
    expect(find.text('Folder on the server'), findsNothing);
    await tester.enterText(_field('Name, such as myapp'), 'shop');
    await app.tap(tester, 'Check');

    expect(find.byType(ComposeReviewScreen), findsOneWidget);
    for (final text in ['shop-web-1', 'web:1', 'will be downloaded', '8080 to 80', 'shop_default', 'new', 'never by itself']) {
      expect(find.text(text), findsWidgets, reason: text);
    }
    expect(find.text('PASSWORD'), findsOneWidget);
    expect(find.textContaining('hush'), findsNothing);
    await tester.tap(find.byTooltip('Show the values'));
    await tester.pump();
    expect(find.text('PASSWORD=hush'), findsOneWidget);
    expect(app.daemon.containers, isEmpty);

    await app.tap(tester, 'Create');
    expect(find.text('Everything runs'), findsOneWidget);
    expect(app.daemon.named('shop-web-1')!['State'], 'alive');
    expect(app.awake, [true, false]);

    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
      return null;
    });
    await app.tap(tester, 'Copy the file');
    expect(copied, [_simple]);
    await app.tap(tester, 'Done');
    expect(find.byType(ContainersScreen), findsOneWidget);
    expect(find.byType(ComposeTextScreen), findsNothing);
    expect(find.text('shop-web-1'), findsOneWidget);
  });

  testWidgets('asks only for what the file leaves open', (tester) async {
    final app = _App();
    await app.pump(tester);
    await app.open(tester);
    await app.write(tester, r'''
name: shop
services:
  a:
    image: x:${TAG}
    environment: {P: "${DB_PASSWORD}"}
    env_file: one.env
    volumes: ["./d:/d"]
''');
    expect(_field('Name, such as myapp'), findsNothing);
    expect(_field('TAG'), findsOneWidget);
    expect(tester.widget<TextField>(_field('DB_PASSWORD')).obscureText, isTrue);
    expect(find.text('Text of one.env'), findsOneWidget);

    await app.tap(tester, 'Check');
    expect(find.text('Say which folder on the server ./ stands for'), findsOneWidget);
    expect(find.textContaining('Paste the text of one.env'), findsOneWidget);

    await tester.enterText(_field('Text of the .env file, if there is one'), 'TAG=9');
    await tester.pump(const Duration(milliseconds: 400));
    expect(_field('TAG'), findsNothing);
    await tester.enterText(_field('DB_PASSWORD'), 'pw');
    await tester.enterText(_field('The app cannot read it from the server'), 'Q=1');
    await tester.enterText(_field('Folder, such as /home/me/myapp'), '/srv/shop');
    await app.tap(tester, 'Check');
    expect(find.text('x:9'), findsOneWidget);
    expect(find.text('/srv/shop/d to /d'), findsOneWidget);
    await tester.tap(find.byTooltip('Show the values'));
    await tester.pump();
    expect(find.text('P=pw'), findsOneWidget);
    expect(find.text('Q=1'), findsOneWidget);
  });

  testWidgets('one that must not be blank stops', (tester) async {
    final app = _App();
    await app.pump(tester);
    await app.open(tester);
    await app.write(tester, 'name: shop\nservices:\n  a:\n    image: x\n    environment:\n      P: "\${DB_PASSWORD:?must be set}"\n');
    await app.tap(tester, 'Check');
    expect(find.text('DB_PASSWORD must not be empty'), findsOneWidget);
    expect(find.byType(ComposeReviewScreen), findsNothing);
    await tester.enterText(_field('DB_PASSWORD'), 'pw');
    await tester.pump(const Duration(milliseconds: 400));
    expect(_field('DB_PASSWORD'), findsOneWidget);
    await app.tap(tester, 'Check');
    expect(find.byType(ComposeReviewScreen), findsOneWidget);
  });

  testWidgets('a value that makes a path relative brings up the folder', (tester) async {
    final app = _App();
    await app.pump(tester);
    await app.open(tester);
    await app.write(tester, 'name: shop\nservices:\n  a:\n    image: x\n    volumes: ["\${LOC}:/d"]\n');
    expect(find.text('Folder on the server'), findsNothing);
    await tester.enterText(_field('LOC'), './library');
    await app.tap(tester, 'Check');
    expect(find.text('Look at the fields below the text first'), findsOneWidget);
    await tester.enterText(_field('Folder, such as /home/me/myapp'), '/srv/shop');
    await app.tap(tester, 'Check');
    expect(find.text('/srv/shop/library to /d'), findsOneWidget);
  });

  testWidgets('a .env file can be given when every variable has a default', (tester) async {
    final app = _App();
    await app.pump(tester);
    await app.open(tester);
    await app.write(tester, 'name: shop\nservices: {a: {image: "x:\${TAG:-1}"}}');
    expect(find.text('Every variable has a value or a default.'), findsOneWidget);
    await tester.enterText(_field('Text of the .env file, if there is one'), 'TAG=2');
    await app.tap(tester, 'Check');
    expect(find.text('x:2'), findsOneWidget);
  });

  testWidgets('Paste asks before it replaces a text', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform,
        (call) async => call.method == 'Clipboard.getData' ? {'text': 'A=1'} : null);
    final app = _App();
    await app.pump(tester);
    await app.open(tester);
    await app.write(tester, _simple);
    await tester.tap(find.byTooltip('Paste'));
    await tester.pumpAndSettle();
    await app.tap(tester, 'Cancel');
    expect(tester.widget<TextField>(_field('Compose file')).controller!.text, _simple);
    await tester.tap(find.byTooltip('Paste'));
    await tester.pumpAndSettle();
    await app.tap(tester, 'Replace');
    expect(tester.widget<TextField>(_field('Compose file')).controller!.text, 'A=1');
  });

  testWidgets('a mistake is told with its line, and leads there', (tester) async {
    final app = _App();
    await app.pump(tester);
    await app.open(tester);
    await app.write(tester, 'name: a\nservices:\n  a:\n    image: x\n    gpus: all\n');
    await app.tap(tester, 'Check');
    expect(find.byType(ComposeReviewScreen), findsNothing);
    expect(find.text('The app does not support "a: gpus"'), findsOneWidget);
    await app.tap(tester, 'Line 5');
    final field = tester.widget<TextField>(_field('Compose file')).controller!;
    expect(field.selection.textInside(field.text), '    gpus: all');
  });

  testWidgets('what the server says no to keeps Create off', (tester) async {
    final app = _App()..daemon.addContainer('b', labels: {'com.docker.compose.project': 'shop'});
    await app.pump(tester);
    await app.open(tester);
    await app.write(tester, 'name: shop\n$_simple');
    await app.tap(tester, 'Check');
    expect(find.textContaining('There is a stack "shop"'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Create')).onPressed, isNull);
  });

  testWidgets('a failure can be tried again, or removed and corrected', (tester) async {
    final app = _App();
    app.daemon.pullError = 'denied';
    await app.pump(tester);
    await app.open(tester);
    await app.write(tester, 'name: shop\n$_simple');
    await app.tap(tester, 'Check');
    await app.tap(tester, 'Create');
    expect(find.text('Not finished'), findsOneWidget);
    expect(find.textContaining('denied'), findsOneWidget);
    app.daemon
      ..pullError = null
      ..refuse['POST /containers/create'] = (500, 'no room');
    await app.tap(tester, 'Try again');
    expect(find.textContaining('no room'), findsOneWidget);
    expect(app.daemon.networks, isNotEmpty);
    await app.tap(tester, 'Remove what was made');
    expect(app.daemon.networks, isEmpty);
    await app.tap(tester, 'Back to the text');
    expect(tester.widget<TextField>(_field('Compose file')).controller!.text, contains('web:1'));
    app.daemon.refuse.clear();
    await app.tap(tester, 'Check');
    await app.tap(tester, 'Create');
    expect(find.text('Everything runs'), findsOneWidget);
  });

  testWidgets('the + leads back to one that is not finished', (tester) async {
    final app = _App();
    app.daemon.pullError = 'denied';
    await app.pump(tester);
    await app.open(tester);
    await app.write(tester, 'name: shop\n$_simple');
    await app.tap(tester, 'Check');
    await app.tap(tester, 'Create');
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    await app.tap(tester, 'Discard');
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    expect(find.text('Go on with "shop", which is not finished'), findsOneWidget);
    await app.tap(tester, 'From a Compose file');
    expect(find.text('Not finished'), findsOneWidget);
    await app.tap(tester, 'Leave it as it is');
    expect(find.byType(ComposeReviewScreen), findsNothing);
  });

  testWidgets('leaving asks only when there is a text', (tester) async {
    final app = _App();
    await app.pump(tester);
    await app.open(tester);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(ComposeTextScreen), findsNothing);
    await app.open(tester);
    await app.write(tester, 'x');
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Discard the text?'), findsOneWidget);
    await app.tap(tester, 'Stay');
    expect(_field('Compose file'), findsOneWidget);
  });

  testWidgets('the keyboard neither changes the text nor learns it', (tester) async {
    final app = _App();
    await app.pump(tester);
    await app.open(tester);
    final field = tester.widget<TextField>(_field('Compose file'));
    expect((field.autocorrect, field.enableSuggestions, field.enableIMEPersonalizedLearning), (false, false, false));
    expect(field.smartQuotesType, SmartQuotesType.disabled);
  });

  testWidgets('Check stays above the keyboard', (tester) async {
    final app = _App();
    await app.pump(tester, size: const Size(400, 800));
    await app.open(tester);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    expect(tester.getRect(find.widgetWithText(FilledButton, 'Check')).bottom, lessThanOrEqualTo(500));
    expect(tester.getRect(_field('Compose file')).top, lessThan(200));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a read-only phone cannot begin', (tester) async {
    final app = _App();
    await app.pump(tester, role: AgentRole.readonly);
    await tester.tap(find.byType(FloatingActionButton), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.text('From a Compose file'), findsNothing);
    expect(find.text(WriteGate.message), findsOneWidget);
  });

  testWidgets('fits with large text on a narrow phone', (tester) async {
    final app = _App()..daemon.lives['web:1'] = ['exited:1'];
    await app.pump(tester, textScale: 2, size: const Size(320, 640));
    await app.open(tester);
    await app.write(tester, 'name: shop\n${_simple.replaceFirst('image', 'privileged: true\n    volumes: [/var/run/docker.sock:/s, "vv:/v"]\n    image')}volumes: {vv: }\n');
    await app.tap(tester, 'Check');
    expect(find.textContaining('control the whole server'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Volumes'), 200, scrollable: find.byType(Scrollable).first);
    await app.tap(tester, 'Create');
    expect(find.text('Made, but look at this'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
