import 'package:flutter_test/flutter_test.dart';
import 'package:docker_mobile/src/api/models/docker_container.dart';

void main() {
  test('parses a /containers/json element', () {
    final json = {
      'Id': 'abc123',
      'Names': ['/web'],
      'Image': 'nginx:latest',
      'State': 'running',
      'Status': 'Up 2 hours',
    };
    final c = DockerContainer.fromJson(json);
    expect(c.id, 'abc123');
    expect(c.names, ['/web']);
    expect(c.image, 'nginx:latest');
    expect(c.state, 'running');
    expect(c.status, 'Up 2 hours');
  });

  test('defaults all optional fields when absent', () {
    // Only Id present - exercises the ?? [] / ?? '' fallbacks.
    final c = DockerContainer.fromJson({'Id': 'x'});
    expect(c.names, isEmpty);
    expect(c.image, '');
    expect(c.state, '');
    expect(c.status, '');
  });

  test('throws when the required Id is missing', () {
    expect(
      () => DockerContainer.fromJson({'Image': 'busybox'}),
      throwsA(isA<TypeError>()),
    );
  });

  DockerContainer parse(Map<String, dynamic> json) => DockerContainer.fromJson({'Id': '0123456789abcdef', ...json});

  group('health', () {
    test('comes from the Health field first', () {
      final c = parse({'Status': 'Up 2 hours (healthy)', 'Health': {'Status': 'unhealthy', 'FailingStreak': 3}});
      expect(c.health, ContainerHealth.unhealthy);
    });
    for (final (status, health) in [
      ('Up 2 hours (healthy)', ContainerHealth.healthy),
      ('Up 2 hours (unhealthy)', ContainerHealth.unhealthy),
      ('Up 3 seconds (health: starting)', ContainerHealth.starting),
      ('Up 12 days', ContainerHealth.none),
    ]) {
      test('comes from "$status" on daemons without the field', () => expect(parse({'Status': status}).health, health));
    }
  });

  test('the exit code comes from the status text', () {
    expect(parse({'Status': 'Exited (137) 4 seconds ago'}).exitCode, 137);
    expect(parse({'Status': 'Exited (0) 2 days ago'}).exitCode, 0);
    expect(parse({'Status': 'Up 2 days'}).exitCode, isNull);
  });

  test('ports, image, volumes and networks', () {
    final c = parse({
      'ImageID': 'sha256:aa',
      'Ports': [
        {'IP': '0.0.0.0', 'PrivatePort': 8096, 'PublicPort': 8097, 'Type': 'tcp'},
        {'PrivatePort': 1900, 'Type': 'udp'},
      ],
      'Mounts': [
        {'Type': 'volume', 'Name': 'data', 'Source': '/var/lib/docker/volumes/data/_data'},
        {'Type': 'bind', 'Source': '/srv'},
      ],
      'HostConfig': {'NetworkMode': 'flaresolverr_default'},
      'NetworkSettings': {
        'Networks': {
          'lennox_default': {'NetworkID': 'n1'},
        },
      },
    });
    expect(c.imageId, 'sha256:aa');
    expect(c.ports, hasLength(2));
    expect((c.ports.first.publicPort, c.ports.first.privatePort, c.ports.first.type), (8097, 8096, 'tcp'));
    expect((c.ports.last.publicPort, c.ports.last.privatePort, c.ports.last.type), (null, 1900, 'udp'));
    expect(c.volumeNames, {'data'});
    expect(c.networkIds, {'n1'});
    expect(c.networkNames, {'lennox_default', 'flaresolverr_default'});
  });

  test('the stack is the Compose project, and a blank one is none', () {
    DockerContainer labelled(String v) => parse({'Labels': {'com.docker.compose.project': v}});
    expect(labelled('lennox').stack, 'lennox');
    expect(labelled('').stack, isNull);
    expect(labelled('  ').stack, isNull);
    expect(parse({}).stack, isNull);
  });

  test('the name has no slash, and falls back to the short id', () {
    expect(parse({'Names': ['/plex']}).name, 'plex');
    expect(parse({}).name, '0123456789ab');
    expect(DockerContainer.fromJson({'Id': 'x'}).name, 'x');
  });

  test('an entry with only an id, and one full of nulls, parse', () {
    for (final c in [
      parse({}),
      parse({'Labels': null, 'Ports': null, 'Mounts': null, 'NetworkSettings': null, 'HostConfig': null, 'Health': null}),
    ]) {
      expect(c.labels, isEmpty);
      expect(c.ports, isEmpty);
      expect(c.volumeNames, isEmpty);
      expect(c.networkIds, isEmpty);
      expect(c.networkNames, isEmpty);
      expect(c.health, ContainerHealth.none);
    }
  });

  test('a name that a link gave it is not its name', () {
    expect(parse({'Names': ['/plain/db', '/dbx']}).name, 'dbx');
    expect(parse({'Names': ['/plain/db', '/dbx']}).linkedBy, {'plain'});
    expect(parse({'Names': ['/dbx']}).linkedBy, isEmpty);
  });
}
