import 'dart:async';

import 'package:docker_mobile/src/api/models/docker_container.dart';
import 'package:docker_mobile/src/api/models/docker_network.dart';
import 'package:docker_mobile/src/state/providers.dart';
import 'package:docker_mobile/src/state/usage.dart';
import 'package:docker_mobile/src/ui/widgets/resource_widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

DockerNetwork net(String name, {String id = '', String scope = 'local', String driver = 'bridge'}) =>
    DockerNetwork(id: id.isEmpty ? 'id-$name' : id, name: name, driver: driver, scope: scope);

void main() {
  const stopped = DockerContainer(
    id: 'c', names: ['/c'], image: 'x', state: 'exited', status: 'Exited (0) 1 day ago',
    imageId: 'sha256:used', volumeNames: {'data'}, networkIds: {'n1'}, networkNames: {'attached', 'named'},
  );
  final usage = usageOf([stopped]);

  test('a stopped container keeps its image and volumes in use', () {
    expect(usage.image('sha256:used'), isTrue);
    expect(usage.image('sha256:other'), isFalse);
    expect(usage.volume('data'), isTrue);
    expect(usage.volume('old'), isFalse);
  });

  test('a network is in use when attached, and when only the settings name it', () {
    expect(usage.network(net('attached', id: 'n1')), isTrue);
    expect(usage.network(net('named')), isTrue);
    expect(usage.network(net('left')), isFalse);
  });

  test('nothing is said about networks Docker made or that belong to a swarm', () {
    for (final name in ['bridge', 'host', 'none', 'docker_gwbridge']) {
      expect(usage.network(net(name)), isNull, reason: name);
    }
    expect(usage.network(net('web', scope: 'swarm', driver: 'overlay')), isNull);
  });

  test('without the container list nothing is known, also when it fails later', () async {
    final first = Completer<List<DockerContainer>>();
    var reads = 0;
    final container = ProviderContainer(overrides: [
      containersProvider.overrideWith((ref) => ++reads == 1 ? first.future : throw StateError('down')),
    ]);
    addTearDown(container.dispose);
    container.listen(usageProvider, (_, _) {});
    expect(container.read(usageProvider), isNull);
    first.complete([stopped]);
    await container.read(containersProvider.future);
    expect(container.read(usageProvider)!.volume('data'), isTrue);
    container.invalidate(containersProvider);
    await container.pump();
    await container.pump();
    expect(container.read(usageProvider), isNull);
  });

  test('sizes', () {
    expect(formatImageSize(6815744), '6.5 MB');
    expect(formatImageSize(4200385741), '3.9 GB');
    expect(formatImageSize(1024 * 1024 * 1024), '1.0 GB');
  });
}
