import '../api/models/docker_container.dart';
import '../api/models/docker_image.dart';
import '../api/models/docker_network.dart';
import '../api/models/docker_volume.dart';
import '../state/container_view.dart' show isRunning;
import '../state/update_check.dart' show withTag;
import 'compose_file.dart';

/// What is on the server now.
class ServerLook {
  final List<DockerContainer> containers;
  final List<DockerImage> images;
  final List<DockerNetwork> networks;
  final List<DockerVolume> volumes;
  const ServerLook({this.containers = const [], this.images = const [], this.networks = const [], this.volumes = const []});

  bool hasImage(String ref) {
    final wanted = _plainRef(ref);
    return images.any((i) => i.id == ref || i.repoTags.any((t) => _plainRef(t) == wanted));
  }

  /// `docker.io/library/nginx` and `nginx:latest` are the same to Docker.
  static String _plainRef(String ref) => withTag(ref).replaceFirst(RegExp(r'^(index\.)?docker\.io/'), '').replaceFirst(RegExp('^library/'), '');
}

class PlannedResource {
  final ComposeResource resource;

  /// It is on the server and will be used as it is.
  final bool there;

  /// For Docker's create, with the labels of Compose.
  final Map<String, dynamic> body;
  const PlannedResource(this.resource, {required this.there, required this.body});
  String get name => resource.name;
}

class PlannedService {
  final ComposeService service;
  final bool download;

  /// For Docker's create, with the labels of Compose and the main network.
  /// `service:NAME` still has to become the id of that container.
  final Map<String, dynamic> body;

  /// To attach before the start: Docker takes only one with the create.
  final Map<String, Map<String, dynamic>> moreNetworks;
  const PlannedService(this.service, {required this.download, required this.body, required this.moreNetworks});
  String get containerName => service.containerName;
}

class StackPlan {
  final String name;

  /// In the order to make them.
  final List<PlannedService> services;
  final List<PlannedResource> networks, volumes;

  /// What the user should know before; none of it stops.
  final List<String> warnings;
  final List<Problem> problems;
  const StackPlan({
    required this.name,
    required this.services,
    required this.networks,
    required this.volumes,
    required this.warnings,
    required this.problems,
  });
}

const _label = 'com.docker.compose';

/// Compose sees only containers with a hash. This one matches no file, so
/// `docker compose up` makes the containers anew once and has them from then
/// on. It must never be on a volume or a network: Compose would offer to make
/// the volume anew, and the data would be gone.
const kConfigHash = 'docker-mobile';

/// Works out what [file] makes on a server that looks like [look].
StackPlan planStack(ComposeFile file, ServerLook look) {
  final problems = [...file.problems];
  final warnings = <String>[];
  final own = {'$_label.project': file.name};

  if (file.name.isNotEmpty && look.containers.any((c) => c.stack == file.name)) {
    problems.add(Problem(null, 'There is a stack "${file.name}" on the server already. Choose another name'));
  }

  PlannedResource network(ComposeResource n) {
    final there = look.networks.where((o) => o.name == n.name).firstOrNull;
    if (n.external && there == null) {
      problems.add(Problem(n.line, 'The network "${n.name}" is not on the server'));
    } else if (!n.external && there != null && there.labels['$_label.project'] != file.name) {
      problems.add(Problem(n.line, 'There is another network "${n.name}" on the server. To use it, write "external: true" for it'));
    }
    return PlannedResource(n, there: there != null, body: {
      ...n.body,
      'Labels': {...?n.body['Labels'] as Map?, ...own, '$_label.network': n.key},
    });
  }

  PlannedResource volume(ComposeResource v) {
    final there = look.volumes.any((o) => o.name == v.name);
    if (v.external && !there) {
      problems.add(Problem(v.line, 'The volume "${v.name}" is not on the server'));
    } else if (!v.external && there) {
      warnings.add('The volume "${v.name}" is on the server already. It is used with everything that is in it.');
    }
    return PlannedResource(v, there: there, body: {
      ...v.body,
      'Labels': {...?v.body['Labels'] as Map?, ...own, '$_label.volume': v.key},
    });
  }

  final networks = [for (final n in file.networks) network(n)];
  final volumes = [for (final v in file.volumes) volume(v)];

  final names = <String>{};
  final ports = _Ports([
    for (final c in look.containers)
      if (isRunning(c))
        for (final p in c.ports)
          if (p.publicPort != null) (ip: p.ip ?? '', port: p.publicPort!, protocol: p.type, by: c.name),
  ]);
  final services = <PlannedService>[];
  for (final s in file.services) {
    if (!names.add(s.containerName)) {
      problems.add(Problem(s.line, 'Two services have the container name "${s.containerName}"'));
    } else if (look.containers.any((c) => c.names.contains('/${s.containerName}') || c.name == s.containerName)) {
      problems.add(Problem(s.line, 'There is a container "${s.containerName}" on the server already'));
    }
    ports.take(s, problems);
    _warn(s, warnings);
    final there = look.hasImage(s.image);
    if (s.hasBuild && s.image.isNotEmpty && !there) {
      warnings.add('${s.name}: the app cannot build the image and will try to download ${s.image} instead.');
    }
    services.add(PlannedService(
      s,
      download: !there,
      body: {
        ...s.body,
        'Labels': {
          ...?s.body['Labels'] as Map?,
          ...own,
          '$_label.config-hash': kConfigHash,
          '$_label.container-number': '1',
          '$_label.oneoff': 'False',
          '$_label.service': s.name,
          '$_label.depends_on': [
            for (final MapEntry(key: name, value: d) in s.dependsOn.entries) '$name:${d.condition}:${d.restart}',
          ].join(','),
          if (file.folder != null) '$_label.project.working_dir': file.folder!,
        },
        if (s.networks.isNotEmpty)
          'NetworkingConfig': {
            'EndpointsConfig': {s.networks.keys.first: s.networks.values.first},
          },
      },
      moreNetworks: {
        for (final e in s.networks.entries.skip(1)) e.key: e.value,
      },
    ));
  }
  return StackPlan(name: file.name, services: services, networks: networks, volumes: volumes, warnings: warnings, problems: problems);
}

typedef _Port = ({String ip, int port, String protocol, String by});

/// Who has which port of the server.
class _Ports {
  final List<_Port> _taken;
  _Ports(this._taken);

  static bool _anywhere(String ip) => ip.isEmpty || ip == '0.0.0.0' || ip == '::';
  static bool _clash(String a, String b) =>
      a == b || a.isEmpty || b.isEmpty || a.contains(':') == b.contains(':') && (_anywhere(a) || _anywhere(b));

  void take(ComposeService s, List<Problem> problems) {
    final bindings = s.host['PortBindings'] as Map<String, List<Map<String, String>>>? ?? const {};
    // Docker ignores the list there; the container has the ports it opens.
    if (s.host['NetworkMode'] == 'host') return;
    final mine = <_Port>[];
    for (final MapEntry(key: inside, value: all) in bindings.entries) {
      for (final b in all) {
        // Nothing or a range: Docker picks one that is free.
        final port = int.tryParse(b['HostPort'] ?? '');
        if (port == null || port == 0) continue;
        final protocol = inside.split('/').last, ip = b['HostIp'] ?? '';
        final other = [..._taken, ...mine].where((t) => t.port == port && t.protocol == protocol && _clash(t.ip, ip)).firstOrNull;
        if (other != null) {
          problems.add(Problem(s.line, 'Port $port, wanted by ${s.name}, is used by ${other.by}'));
        }
        mine.add((ip: ip, port: port, protocol: protocol, by: s.name));
      }
    }
    _taken.addAll(mine);
  }
}

/// Whoever can write in one of these, or in anything below it, can become
/// root on the server; and most of them hold secrets.
const _system = [
  '/bin', '/boot', '/dev', '/etc', '/lib', '/lib64', '/opt/containerd', '/proc', '/root', '/run', '/sbin', '/sys', '/usr', //
  '/var/lib/containerd', '/var/lib/docker', '/var/run', '/var/spool/cron',
];

/// Below those, but usual and harmless.
const _harmless = [
  '/dev/bus/usb', '/dev/serial', '/dev/dri', '/dev/input', '/dev/net/tun', '/dev/shm', '/dev/snd', '/etc/localtime', '/etc/timezone', //
  '/usr/share/zoneinfo',
];

/// These only when nothing can be written: what is in them, root loads or runs.
const _harmlessToRead = ['/lib/modules', '/run/udev'];

bool _opensServer(String path, {required bool readOnly}) {
  bool within(String folder) => path == folder || path.startsWith('$folder/');
  // One that holds such a folder is no better.
  bool holds(String folder) => path == '/' || folder.startsWith('$path/');
  if (path == '/home' || _system.any(holds) || path.split('/').contains('.ssh')) return true;
  return _system.any(within) && !_harmless.any(within) && !(readOnly && _harmlessToRead.any(within)) && !path.startsWith('/dev/tty');
}

final _sockets = RegExp(r'/(docker|containerd|podman|crio|dockershim)\.sock$');
final _disks = RegExp(r'^/dev/((sd|hd|vd|xvd|nvme|mmcblk|md|dm-|mapper|disk|loop|sg)|k?mem$|port$)');
const _strongCaps = {'ALL', 'CAP_SYS_ADMIN', 'CAP_SYS_MODULE', 'CAP_SYS_PTRACE', 'CAP_SYS_RAWIO', 'CAP_DAC_READ_SEARCH', 'CAP_BPF'};

void _warn(ComposeService s, List<String> warnings) {
  final host = s.host;
  final reasons = [
    if (host['Privileged'] == true) 'it is privileged',
    for (final p in s.hostPaths)
      if (_sockets.hasMatch(p.path))
        'it gets the socket of Docker or another engine'
      else if (_disks.hasMatch(p.path))
        'it gets the device ${p.path}'
      else if (_opensServer(p.path, readOnly: p.readOnly))
        'it gets the folder ${p.path}',
    for (final d in (host['Devices'] as List? ?? const []).cast<Map>())
      if (_disks.hasMatch('${d['PathOnHost']}')) 'it gets the device ${d['PathOnHost']}',
    if (host['PidMode'] == 'host') 'it sees all processes',
    for (final c in host['CapAdd'] as List? ?? const [])
      if (_strongCaps.contains(c)) 'it gets $c',
  ];
  if (reasons.isNotEmpty) warnings.add('${s.name} can control the whole server: ${reasons.join(', ')}.');
  if (host['NetworkMode'] == 'host') warnings.add('${s.name} uses the network of the server directly: all its ports are open there.');
  for (final p in s.hostPaths) {
    if (_looksLikeFile(p.path)) {
      warnings.add('${s.name}: the file ${p.path} has to be on the server already. Otherwise Docker makes a folder of that name.');
    }
  }
}

bool _looksLikeFile(String path) =>
    RegExp(r'[^/.]\.(ya?ml|json|toml|ini|conf|cfg|config|env|txt|xml|sh|py|js|ts|php|html|css|sql|db|sqlite3?|log|key|pem|crt|cert|cer|p12|lua|rb|properties|cnf|list|rules|htpasswd)$',
            caseSensitive: false)
        .hasMatch(path) ||
    RegExp(r'/\.(env|htpasswd)$').hasMatch(path) || path.endsWith('/Caddyfile');
