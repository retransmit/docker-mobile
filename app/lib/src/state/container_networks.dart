import '../api/models/container_detail.dart';
import '../api/models/docker_network.dart';

/// Why the networks of [c] cannot be changed, or null.
String? whyNotNetworks(ContainerDetail c) => switch (c.networkMode) {
      'host' => 'This container uses the network of the server directly. Docker cannot attach it to another one.',
      'none' => 'This container was made without a network. Docker cannot attach it to one afterwards.',
      final m when m.startsWith('container:') =>
        'This container uses the network of another one. Change the networks there.',
      _ => null,
    };

/// The networks [c] is not on and could join.
List<DockerNetwork> joinable(List<DockerNetwork> all, ContainerDetail c) {
  final on = {for (final n in c.attached) n.id};
  return [
    for (final n in all)
      if (!on.contains(n.id) &&
          !c.networks.contains(n.name) &&
          !const {'host', 'none', 'ingress'}.contains(n.name) &&
          !const {'host', 'null'}.contains(n.driver) &&
          (n.scope != 'swarm' || n.attachable))
        n,
  ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
}

/// On the default network Docker knows neither names nor fixed addresses.
bool takesNames(DockerNetwork n) => n.name != 'bridge';

/// For Docker's connect.
Map<String, dynamic> endpointFor({String alias = '', String address = ''}) {
  final v6 = address.contains(':');
  return {
    if (alias.trim().isNotEmpty) 'Aliases': [alias.trim()],
    if (address.trim().isNotEmpty) 'IPAMConfig': {v6 ? 'IPv6Address' : 'IPv4Address': address.trim()},
  };
}
