import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/models/docker_container.dart';
import '../api/models/docker_network.dart';
import 'providers.dart';

/// Which images, volumes and networks the containers need, stopped ones
/// included.
class Usage {
  final Set<String> _images, _volumes, _networks;
  const Usage._(this._images, this._volumes, this._networks);

  bool image(String id) => _images.contains(id);

  bool volume(String name) => _volumes.contains(name);

  /// Null for the networks Docker made itself, which cannot be removed, and
  /// for those of a swarm, which can be in use on another machine.
  bool? network(DockerNetwork n) {
    if (const {'bridge', 'host', 'none', 'docker_gwbridge'}.contains(n.name) || n.scope == 'swarm') return null;
    return _networks.contains(n.id) || _networks.contains(n.name);
  }
}

Usage usageOf(List<DockerContainer> all) => Usage._(
      {for (final c in all) c.imageId},
      {for (final c in all) ...c.volumeNames},
      {
        for (final c in all) ...[...c.networkIds, ...c.networkNames],
      },
    );

/// Null until the container list is there, and when it could not be read:
/// nothing may be called unused then.
final usageProvider = Provider<Usage?>((ref) {
  final containers = ref.watch(containersProvider);
  final list = containers.valueOrNull;
  return containers.hasError || list == null ? null : usageOf(list);
});
