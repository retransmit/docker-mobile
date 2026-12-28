import 'dart:convert';
import 'dart:io';

import 'package:docker_mobile/src/api/models/container_detail.dart' show PortMapping;
import 'package:docker_mobile/src/api/models/docker_container.dart';
import 'package:docker_mobile/src/api/models/docker_image.dart';
import 'package:docker_mobile/src/api/models/docker_network.dart';
import 'package:docker_mobile/src/api/models/docker_volume.dart';
import 'package:docker_mobile/src/compose/compose_file.dart';
import 'package:docker_mobile/src/compose/stack_plan.dart';
import 'package:docker_mobile/src/compose/variables.dart';
import 'package:flutter_test/flutter_test.dart';

String _read(String name) => File('test/compose/fixtures/$name').readAsStringSync();

const _keepEmpty = {'Labels', 'Tmpfs', 'ExposedPorts', 'DriverOpts', 'Sysctls', 'Config', 'Options'};

/// Without what is empty, and with lists in one order where Compose's own
/// order changes from run to run.
Object? _plain(Object? v, [String key = '']) {
  if (v is Map) {
    final out = <String, Object?>{};
    for (final k in v.keys.cast<String>().toList()..sort()) {
      if (k == 'com.docker.compose.config-hash') continue;
      final x = _plain(v[k], k);
      final empty = x == null || x == '' || x == 0 || x == false || x is Map && x.isEmpty || x is List && x.isEmpty;
      if (k == 'com.docker.compose.depends_on' && empty) continue;
      if (empty && !_keepEmpty.contains(key) && !(k == 'Cmd' || k == 'Entrypoint') && key != 'EndpointsConfig') continue;
      out[k] = x;
    }
    return out;
  }
  if (v is List) {
    final list = [for (final x in v) _plain(x)];
    if (const {'Env', 'Binds', 'Mounts', 'Ulimits', 'ExtraHosts', 'Aliases'}.contains(key)) {
      list.sort((a, b) => jsonEncode(a).compareTo(jsonEncode(b)));
    }
    return list;
  }
  if (v is String) {
    if (key.endsWith('depends_on')) return (v.split(',')..sort()).join(',');
    if (key.endsWith('Mode') && (v.startsWith('container:') || v.startsWith('service:'))) return 'another container';
  }
  return v;
}

/// The create of [s] as if Docker took all networks with it.
Map<String, dynamic> _whole(PlannedService s) => {
      ...s.body,
      if (s.service.networks.isNotEmpty) 'NetworkingConfig': {'EndpointsConfig': s.service.networks},
    };

void main() {
  final variables = parseEnvFile(_read('vars.env')).map((k, v) => MapEntry(k, v ?? ''))..['NAME'] = 'nm';
  final envFiles = {for (final f in ['one.env', 'two.env', 'three.env', 'four.env']) f: _read(f)};
  for (final stack in ['basic', 'full', 'nets', 'vars', 'odd', 'more']) {
    group('$stack.yml makes what Compose makes', () {
      late final file = readCompose(_read('$stack.yml'),
          name: stack, folder: '/tmp/stack', variables: variables, envFiles: envFiles);
      late final plan = planStack(file, const ServerLook());
      late final want = jsonDecode(_read('$stack.json')) as Map<String, dynamic>;

      if (stack == 'more') {
        // Compose hands "./data" on, and Docker then does not find it.
        test('but for a bound volume that cannot work', () => expect(file.problems.single.text, contains('have to start with /')));
        return;
      }
      test('without a problem of the file', () => expect(file.problems, isEmpty));
      test('containers', () {
        final containers = want['containers'] as Map<String, dynamic>;
        expect(plan.services.map((s) => s.containerName), unorderedEquals(containers.keys));
        for (final s in plan.services) {
          expect(_plain(_whole(s)), _plain(containers[s.containerName]), reason: s.containerName);
        }
      });
      test('networks and volumes', () {
        for (final (planned, wanted) in [(plan.networks, want['networks']), (plan.volumes, want['volumes'])]) {
          final ours = {for (final r in planned) if (!r.resource.external) r.name: _plain(r.body)};
          expect(ours, _plain(wanted));
        }
      });
    });
  }

  test('more.yml makes what Compose makes once its bound volume has a whole path', () {
    final file = readCompose(_read('more.yml').replaceFirst('./data', '/data'), name: 'more', folder: '/tmp/stack', envFiles: envFiles);
    expect(file.problems, isEmpty);
    final want = jsonDecode(_read('more.json').replaceFirst('./data', '/data')) as Map<String, dynamic>;
    final plan = planStack(file, const ServerLook());
    expect(_plain(_whole(plan.services.single)), _plain((want['containers'] as Map)['more-a-1']));
    expect({for (final v in plan.volumes) v.name: _plain(v.body)}, _plain(want['volumes']));
    expect(plan.problems, isEmpty); // two times port 0 is any two free ones
  });

  test('only containers have a hash', () {
    final plan = planStack(readCompose(_read('basic.yml'), name: 's', folder: '/x'), const ServerLook());
    for (final r in [...plan.networks, ...plan.volumes]) {
      expect((r.body['Labels'] as Map).keys, isNot(contains('com.docker.compose.config-hash')));
      expect(r.body['Labels'], containsPair('com.docker.compose.project', 's'));
    }
    for (final s in plan.services) {
      expect(s.body['Labels'], containsPair('com.docker.compose.config-hash', 'docker-mobile'));
    }
  });

  test('a file cannot set the labels that tell whose stack it is', () {
    final plan = planStack(
        readCompose('services: {a: {image: x, labels: {com.docker.compose.project: other}}}', name: 's'), const ServerLook());
    expect((plan.services.single.body['Labels'] as Map)['com.docker.compose.project'], 's');
  });

  StackPlan plan(String text, [ServerLook look = const ServerLook()]) => planStack(readCompose(text, name: 's', folder: '/srv/s'), look);
  DockerContainer container(String name, {String state = 'running', String? stack, List<PortMapping> ports = const []}) => DockerContainer(
      id: name, names: ['/$name'], image: 'x', state: state, status: '', ports: ports,
      labels: {'com.docker.compose.project': ?stack});

  group('stops when', () {
    void stops(String what, String text, ServerLook look, String message) =>
        test(what, () => expect(plan(text, look).problems.map((p) => p.text).join('\n'), contains(message)));
    const one = 'services: {a: {image: x, ports: ["8080:80"]}}';
    stops('the stack is there', one, ServerLook(containers: [container('b', state: 'exited', stack: 's')]), 'a stack "s" on the server already');
    stops('the container name is taken', one, ServerLook(containers: [container('s-a-1', state: 'exited')]), 'a container "s-a-1"');
    stops('two services have one name', 'services: {a: {image: x, container_name: cc}, b: {image: x, container_name: cc}}',
        const ServerLook(), 'Two services');
    stops('an external network is missing', '$one\nnetworks: {default: {external: true, name: n}}', const ServerLook(), 'network "n" is not on');
    stops('an external volume is missing', 'services: {a: {image: x, volumes: ["vv:/v"]}}\nvolumes: {vv: {external: true}}', const ServerLook(),
        'volume "vv" is not on');
    stops('the network belongs to someone else', one,
        const ServerLook(networks: [DockerNetwork(id: '1', name: 's_default', driver: 'bridge', scope: 'local')]), 'external: true');
    stops('the port is used', one,
        ServerLook(containers: [container('web', ports: const [PortMapping(ip: '0.0.0.0', privatePort: 1, publicPort: 8080, type: 'tcp')])]),
        'Port 8080, wanted by a, is used by web');
    stops('two services want one port', 'services: {a: {image: x, ports: ["1:1"]}, b: {image: x, ports: ["127.0.0.1:1:2"]}}', const ServerLook(),
        'Port 1, wanted by b, is used by a');
  });

  test('a port is free when it is of a stopped container, another protocol or another address', () {
    const taken = [PortMapping(ip: '127.0.0.2', privatePort: 1, publicPort: 8080, type: 'tcp'), PortMapping(ip: '', privatePort: 1, publicPort: 8080, type: 'udp')];
    final look = ServerLook(containers: [
      container('a', ports: taken),
      container('b', state: 'exited', ports: const [PortMapping(ip: '', privatePort: 1, publicPort: 8080, type: 'tcp')]),
    ]);
    expect(plan('services: {a: {image: x, ports: ["127.0.0.1:8080:80", "90"]}}', look).problems, isEmpty);
    expect(plan('services: {a: {image: x, network_mode: host, ports: ["1:1"]}, b: {image: x, ports: ["1:1"]}}').problems, isEmpty);
  });

  test('its own leftover network is used again, and a volume with a word about it', () {
    final p = plan(
        'services: {a: {image: x, volumes: ["vv:/v"]}}\nvolumes: {vv: }',
        const ServerLook(networks: [
          DockerNetwork(id: '1', name: 's_default', driver: 'bridge', scope: 'local', labels: {'com.docker.compose.project': 's'})
        ], volumes: [
          DockerVolume(name: 's_vv', driver: 'local', mountpoint: '', createdAt: '', scope: 'local', labels: {}, options: {})
        ]));
    expect(p.problems, isEmpty);
    expect((p.networks.single.there, p.volumes.single.there), (true, true));
    expect(p.warnings.single, contains('"s_vv" is on the server already'));
  });

  test('downloads only what is not there', () {
    const look = ServerLook(images: [DockerImage(id: 'sha256:1', repoTags: ['nginx:latest', 'ghcr.io/a/b:2'], size: 0, created: 0)]);
    bool download(String image) => plan('services: {a: {image: "$image"}}', look).services.single.download;
    expect([download('nginx'), download('docker.io/library/nginx:latest'), download('ghcr.io/a/b:2')], [false, false, false]);
    expect([download('nginx:1'), download('ghcr.io/a/b')], [true, true]);
  });

  group('warns about', () {
    void warns(String settings, String message) => test(settings, () {
          final warnings = plan('services: {a: {image: x, $settings}}').warnings;
          expect(warnings.join('\n'), contains(message));
        });
    warns('privileged: true', 'control the whole server: it is privileged');
    warns('volumes: ["/var/run/docker.sock:/var/run/docker.sock:ro"]', 'socket of Docker');
    warns('volumes: ["/:/host"]', 'the folder /');
    warns('pid: host', 'all processes');
    warns('devices: ["/dev/sda:/dev/sda"]', 'the device /dev/sda');
    warns('volumes: ["/run/containerd/containerd.sock:/s"]', 'socket of Docker or another');
    warns('volumes: ["/var/lib/docker/volumes:/v"]', '/var/lib/docker/volumes');
    warns('cap_add: [SYS_ADMIN]', 'CAP_SYS_ADMIN');
    warns('network_mode: host', 'network of the server directly');
    warns('volumes: ["./nginx.conf:/etc/nginx/nginx.conf"]', 'the file /srv/s/nginx.conf has to be on the server');
  });

  test('warns about a volume that is really a folder of the server', () {
    final p = plan('services: {a: {image: x, volumes: ["vv:/v"]}}\nvolumes: {vv: {driver_opts: {type: none, o: "ro,bind", device: /}}}');
    expect(p.warnings.join(), contains('control the whole server: it gets the folder /'));
  });

  for (final (options, what) in [
    ('type: none, o: bind, device: /etc', 'the folder /etc'),
    ('type: ext4, device: /dev/sda1', 'the device /dev/sda1'),
    for (final type in ['cifs', 'smb3', 'nfs', 'tmpfs', 'overlay']) ('type: $type, o: bind, device: /etc', 'the folder /etc'),
    ('type: cifs, o: "rw,rbind", device: //etc', 'the folder /etc'),
    ('type: none, o: "rw, bind", device: /root/.ssh', 'the folder /root/.ssh'),
    ('type: overlay, o: "lowerdir+=/etc,upperdir=/a", device: overlay', 'the folder /etc'),
    ('type: overlay, o: "lowerdir=/,upperdir=/a", device: overlay', 'the folder /'),
  ]) {
    test('warns about a volume with $options', () {
      final p = plan('services: {a: {image: x, volumes: ["vv:/v"]}}\nvolumes: {vv: {driver_opts: {$options}}}');
      expect(p.warnings.join(), contains('control the whole server: it gets $what'));
    });
  }

  for (final path in ['/etc/shadow', '/root/.ssh', '/proc/1', '/boot/efi', '/dev/sda', '/run/systemd', '/var/run/docker', '/usr/bin', '/home/me/.ssh', '/etc/cron.d', '/var/spool', '/opt', '/var', '/home']) {
    test('warns about $path', () {
      expect(plan('services: {a: {image: x, volumes: ["$path:/x"]}}').warnings.join(), contains('control the whole server'));
    });
  }

  test('says nothing about harmless paths below such folders', () {
    const paths = ['/etc/localtime', '/etc/timezone', '/dev/dri', '/dev/ttyUSB0', '/dev/shm', '/dev/net/tun', '/usr/share/zoneinfo', '/run/udev', '/home/me/docker/x', '/var/log/nginx'];
    expect(plan('services: {a: {image: x, volumes: [${paths.map((p) => '"$p:/m$p:ro"').join(', ')}]}}').warnings, isEmpty);
  });

  test('a harmless folder is harmless only as long as it cannot be written to', () {
    for (final path in ['/lib/modules', '/run/udev']) {
      expect(plan('services: {a: {image: x, volumes: ["$path:/x:ro"]}}').warnings, isEmpty, reason: path);
      expect(plan('services: {a: {image: x, volumes: ["$path:/x"]}}').warnings.join(), contains('it gets the folder $path'), reason: path);
      expect(plan('services: {a: {image: x, volumes: [{type: bind, source: $path, target: /x, read_only: true}]}}').warnings, isEmpty);
      expect(plan('services: {a: {image: x, volumes: ["vv:/x:ro"]}}\nvolumes: {vv: {driver_opts: {type: none, o: bind, device: $path}}}').warnings, isEmpty);
    }
  });

  test('an ordinary service has no warnings', () {
    expect(plan('services: {a: {image: x, devices: ["/dev/dri:/dev/dri", "/dev/ttyUSB0:/dev/ttyUSB0"]}}').warnings, isEmpty);
    expect(plan('services: {a: {image: x, cap_add: [NET_ADMIN], volumes: ["./conf.d:/c", "./data:/d", "/srv/media:/m"]}}').warnings, isEmpty);
  });
}
