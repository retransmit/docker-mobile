import 'package:docker_mobile/src/api/models/docker_container.dart';
import 'package:docker_mobile/src/api/models/docker_image.dart';
import 'package:docker_mobile/src/api/models/docker_volume.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/theme/app_theme.dart';
import 'package:docker_mobile/src/ui/containers_screen.dart';
import 'package:docker_mobile/src/ui/images_screen.dart';
import 'package:docker_mobile/src/ui/volumes_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final (what, screen, texts) in const [
    ('containers', ContainersScreen(), ['nginx', 'Up 2 days', 'running']),
    ('images', ImagesScreen(), ['0123456789ab']),
    ('volumes', VolumesScreen(), ['/var/data']),
  ]) {
    testWidgets('an open list of $what follows the phone from light to dark', (tester) async {
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          containersProvider.overrideWith((ref) async => const [
                DockerContainer(id: 'a', names: ['/web'], image: 'nginx', state: 'running', status: 'Up 2 days'),
              ]),
          imagesProvider.overrideWith((ref) async => [
                DockerImage.fromJson({'Id': 'sha256:0123456789abcdef', 'RepoTags': ['x:1'], 'Size': 1}),
              ]),
          volumesProvider.overrideWith((ref) async => [
                DockerVolume.fromJson({'Name': 'v', 'Driver': 'local', 'Mountpoint': '/var/data', 'Scope': 'local'}),
              ]),
        ],
        child: MaterialApp(
          theme: buildAppTheme(ColorScheme.fromSeed(seedColor: Colors.blue)),
          darkTheme: buildAppTheme(ColorScheme.fromSeed(seedColor: Colors.blue, brightness: Brightness.dark)),
          home: screen,
        ),
      ));
      await tester.pumpAndSettle();
      Color color(String text) => tester.renderObject<RenderParagraph>(find.text(text)).text.style!.color!;
      final light = {for (final t in texts) t: color(t)};
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      await tester.pumpAndSettle();
      for (final t in texts) {
        expect(color(t).computeLuminance(), greaterThan(light[t]!.computeLuminance() + 0.1), reason: t);
      }
    });
  }
}
