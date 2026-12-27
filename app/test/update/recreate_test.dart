import 'package:docker_mobile/src/api/models/docker_container.dart';
import 'package:docker_mobile/src/update/recreate.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fixtures.dart';

void main() {
  final v1 = imageFixture('v1'), v2 = imageFixture('v2');
  NewContainer made(Map<String, dynamic> c, {bool many = true, Map<String, dynamic>? image}) =>
      newContainerFor(c, image ?? v1, manyEndpoints: many);
  Map<String, dynamic> body(Map<String, dynamic> c) => made(c).body;
  Map<String, dynamic> host(Map<String, dynamic> c) => body(c)['HostConfig'] as Map<String, dynamic>;
  Map<String, dynamic> endpoints(NewContainer n) =>
      ((n.body['NetworkingConfig'] as Map?)?['EndpointsConfig'] as Map?)?.cast<String, dynamic>() ?? {};
  Map<String, dynamic> web() => containerFixture('web');

  group('what the image brought is left to the new image', () {
    test('variables, command, labels, ports, volumes, health check, folder, signal', () {
      final b = body(web());
      expect(b['Env'], unorderedEquals(['FROM_IMAGE=mine', 'USER_SET=1']));
      for (final key in ['Cmd', 'Entrypoint', 'Healthcheck', 'WorkingDir', 'StopSignal']) {
        expect(b.containsKey(key), isFalse, reason: key);
      }
      expect(b['ExposedPorts'], {'81/udp': {}});
      expect((b['Labels'] as Map).keys, isNot(contains('only.in.1')));
      expect((b['Labels'] as Map)['mine'], 'yes');
      expect(b['StopTimeout'], 2);
      expect(b['Image'], 'localhost:5000/app');
    });

    test('a command of the user keeps the entrypoint of the image', () {
      final c = web();
      (c['Config'] as Map)['Cmd'] = ['mine'];
      expect(body(c)['Cmd'], ['mine']);
      expect(body(c).containsKey('Entrypoint'), isFalse);
    });

    test('with an entrypoint of the user the command stays, even one like the image has', () {
      final c = web();
      (c['Config'] as Map)['Entrypoint'] = ['mine'];
      expect(body(c)['Entrypoint'], ['mine']);
      expect(body(c)['Cmd'], (c['Config'] as Map)['Cmd']);
    });

    test('an entrypoint the user took away stays away', () {
      final b = body(containerFixture('plain'));
      expect(b['Entrypoint'], ['']);
      expect(b['Cmd'], ['sleep', '1000']);
    });
  });

  group('volumes', () {
    test('those without a name are mounted again by their name', () {
      final h = host(web());
      final names = {for (final m in (web()['Mounts'] as List).cast<Map>()) m['Destination']: m['Name']};
      expect(h['Binds'], ['/tmp/upd/bind:/bind:ro', 'shop_named:/named:rw', '${names['/data']}:/data']);
      expect([for (final m in (h['Mounts'] as List).cast<Map>()) (m['Target'], m['Source'])],
          [('/anon', names['/anon']), ('/anon-long', names['/anon-long'])]);
    });
    test('a slash at the end of a path is the same path', () {
      final c = web();
      (c['HostConfig'] as Map)['Binds'] = ['shop_named:/named/:rw'];
      final image = copyOf(v1);
      (image['Config'] as Map)['Volumes'] = {'/data/': <String, Object?>{}};
      final h = made(c, image: image).body['HostConfig'] as Map;
      expect((h['Binds'] as List).where((b) => (b as String).contains('/named')), hasLength(1));
    });
    test('one that is read-only stays so', () {
      final c = web();
      (c['Mounts'] as List).cast<Map>().firstWhere((m) => m['Destination'] == '/data')['RW'] = false;
      expect((host(c)['Binds'] as List).last, endsWith(':/data:ro'));
    });
  });

  group('networks', () {
    test('all of them, with the fixed address and the aliases, without what Docker made up', () {
      final e = endpoints(made(web()));
      expect(e.keys, unorderedEquals(['shop_back', 'shop_front']));
      expect(e['shop_front'], {'IPAMConfig': {'IPv4Address': '10.99.1.9'}, 'Aliases': ['web', 'shopfront'], 'MacAddress': isNotNull});
      expect(e['shop_back'], {'Aliases': ['web'], 'MacAddress': isNotNull});
      expect(made(web()).connect, isEmpty);
    });
    test('an old Docker gets one, the others follow', () {
      final n = made(web(), many: false);
      expect(endpoints(n).keys, ['shop_back']);
      expect(n.connect.keys, ['shop_front']);
      expect(n.connect['shop_front'], containsPair('IPAMConfig', {'IPv4Address': '10.99.1.9'}));
    });
    test('the short id is no alias', () {
      final c = web();
      ((c['NetworkSettings'] as Map)['Networks'] as Map)['shop_back']['Aliases'] = ['web', (c['Id'] as String).substring(0, 12)];
      expect((endpoints(made(c))['shop_back'] as Map)['Aliases'], ['web']);
    });
    test('settings that name a network it is not attached to name one it is', () {
      final c = web();
      (c['HostConfig'] as Map)['NetworkMode'] = 'somewhere_else';
      expect(host(c)['NetworkMode'], 'shop_back');
      expect(endpoints(made(c)).keys, hasLength(2));
    });
    test('settings may name it by its id', () {
      final c = web();
      final id = ((c['NetworkSettings'] as Map)['Networks'] as Map)['shop_front']['NetworkID'];
      (c['HostConfig'] as Map)['NetworkMode'] = id;
      expect(host(c)['NetworkMode'], id);
      expect(endpoints(made(c, many: false)).keys, ['shop_front']);
    });
    test('the network of the host or of another container has no endpoints', () {
      for (final name in ['hostnet', 'shop-side-1']) {
        expect(made(containerFixture(name)).body.containsKey('NetworkingConfig'), isFalse, reason: name);
      }
      expect(host(containerFixture('shop-side-1'))['NetworkMode'], startsWith('container:'));
    });
    test('a MAC address stays, unless it was made from the address the container happened to get', () {
      final c = web();
      ((c['NetworkSettings'] as Map)['Networks'] as Map)['shop_back']['MacAddress'] = '00:11:22:33:44:55';
      expect((endpoints(made(c))['shop_back'] as Map)['MacAddress'], '00:11:22:33:44:55');
      final back = ((c['NetworkSettings'] as Map)['Networks'] as Map)['shop_back'] as Map;
      back['MacAddress'] = '02:42:c0:a8:01:07'; // what people write in Compose files
      expect((endpoints(made(c))['shop_back'] as Map)['MacAddress'], '02:42:c0:a8:01:07');
      back['IPAddress'] = '192.168.1.7';
      expect((endpoints(made(c))['shop_back'] as Map).keys, isNot(contains('MacAddress')));
    });
    test('links are given in the form Docker takes them', () {
      expect(host(containerFixture('plain'))['Links'], ['dbx:db']);
    });
  });

  test('a host name that is the old id, or comes from another container, is left out; a chosen one stays', () {
    expect(body(web()).containsKey('Hostname'), isFalse);
    expect(body(containerFixture('shop-side-1')).containsKey('Hostname'), isFalse);
    expect(body(containerFixture('plain'))['Hostname'], 'myhost');
  });

  test('settings this app does not know are passed on, and nothing is null', () {
    final c = web();
    (c['HostConfig'] as Map)['Brand2030'] = {'a': 1};
    (c['Config'] as Map)['New'] = 'x';
    expect(host(c)['Brand2030'], {'a': 1});
    expect(body(c)['New'], 'x');
    expect(host(web())['Memory'], 64 * 1024 * 1024);
    expect(host(web())['CapDrop'], isNotEmpty);
    // It starts by itself only once it is in its place; a label keeps how.
    expect((host(web())['RestartPolicy'] as Map)['Name'], 'no');
    expect(policyIn(body(web())), {'Name': 'unless-stopped', 'MaximumRetryCount': 0});
    expect(body(web()).values, isNot(contains(null)));
    expect(host(web()).values, isNot(contains(null)));
  });

  test('labels say what it replaces, its name and whether that ran', () {
    final labels = body(web())['Labels'] as Map;
    expect(labels[kReplacesLabel], web()['Id']);
    expect(labels[kNameLabel], 'web');
    expect(labels[kWasRunningLabel], 'true');
    expect(labels['com.docker.compose.project'], 'shop');
    final c = web();
    (c['State'] as Map)['Running'] = false;
    expect((body(c)['Labels'] as Map)[kWasRunningLabel], 'false');
  });

  test('the original is not changed', () {
    final c = web();
    made(c);
    expect(c, web());
  });

  group('what cannot be updated', () {
    final all = [for (final j in fixture('list') as List) DockerContainer.fromJson(j as Map<String, dynamic>)];
    String? why(void Function(Map<String, dynamic> c) change, {String of = 'plain'}) {
      final c = containerFixture(of);
      change(c);
      return whyNotUpdatable(c, all);
    }

    test('a normal one can', () => expect(why((_) {}), isNull));
    test('the agent', () {
      expect(why((c) => (c['Config'] as Map)['Image'] = 'ghcr.io/retransmit/docker-mobile-agent:latest'),
          contains('docker compose pull && docker compose up -d'));
    });
    test('an image fixed by digest or id', () {
      for (final ref in ['a/b@sha256:12', 'sha256:12', (containerFixture('plain')['Image'] as String).substring(7, 19)]) {
        expect(why((c) => (c['Config'] as Map)['Image'] = ref), contains('fixed'), reason: ref);
      }
    });
    test('one that removes itself', () {
      expect(why((c) => (c['HostConfig'] as Map)['AutoRemove'] = true), contains('removes itself'));
    });
    test('one whose network another uses, which is named', () {
      expect(why((_) {}, of: 'web'), allOf(contains('shop-side-1'), contains('network')));
    });
    test('one that is paused', () {
      expect(why((c) => (c['State'] as Map)['Paused'] = true), contains('paused'));
    });
    test('one that another links to, which is named', () {
      expect(why((c) => c['Id'] = all.firstWhere((x) => x.name == 'dbx').id), allOf(contains('plain'), contains('link')));
    });
    test('a Swarm task', () {
      expect(why((c) => ((c['Config'] as Map)['Labels'] as Map)['com.docker.swarm.task.id'] = 'x'), contains('Swarm'));
    });
    test('one of an update that is not finished', () {
      expect(why((c) => ((c['Config'] as Map)['Labels'] as Map)[kReplacesLabel] = all.first.id), contains('not finished'));
      expect(why((c) => ((c['Config'] as Map)['Labels'] as Map)[kReplacesLabel] = 'long gone'), isNull);
    });
  });

  group('differences', () {
    Map<String, dynamic> after(void Function(Map<String, dynamic> c) change) {
      final c = copyOf(web());
      (c['Config'] as Map)['Labels'] = {...body(web())['Labels'] as Map, 'only.in.2': 'yes'};
      change(c);
      return c;
    }

    List<String> diff(Map<String, dynamic> now) =>
        differences(before: web(), after: now, sent: body(web()), newImage: v2);

    test('none in a true copy, with other ids, addresses and image values', () {
      expect(diff(after((c) {
        c['Id'] = 'other';
        (c['Config'] as Map)['Hostname'] = 'other';
        ((c['Config'] as Map)['Env'] as List).add('ONLY_2=yes');
        final h = c['HostConfig'] as Map;
        h['Binds'] = (body(web())['HostConfig'] as Map)['Binds'];
        h['Mounts'] = (body(web())['HostConfig'] as Map)['Mounts'];
        h['CapAdd'] = <String>[]; // null before
        for (final n in ((c['NetworkSettings'] as Map)['Networks'] as Map).values.cast<Map>()) {
          n['IPAddress'] = '';
          n['MacAddress'] = '';
        }
      })), isEmpty);
    });
    test('a volume only the new image has is none', () {
      expect(diff(after((c) => (c['Mounts'] as List).add({'Type': 'volume', 'Name': 'x', 'Destination': '/extra', 'RW': true}))),
          isEmpty);
    });
    test('each thing that is missing is named', () {
      expect(diff(after((c) => (c['Mounts'] as List).removeWhere((m) => (m as Map)['Destination'] == '/anon'))),
          [contains('/anon')]);
      expect(diff(after((c) => (c['Mounts'] as List).cast<Map>().firstWhere((m) => m['Destination'] == '/anon')['Name'] = 'empty')),
          [contains('/anon')]);
      expect(diff(after((c) => (c['HostConfig'] as Map)['PortBindings'] = {})), [contains('PortBindings')]);
      expect(diff(after((c) => ((c['NetworkSettings'] as Map)['Networks'] as Map).remove('shop_back'))), [contains('shop_back')]);
      expect(diff(after((c) => ((c['NetworkSettings'] as Map)['Networks'] as Map)['shop_front']['IPAMConfig'] = null)),
          [contains('shop_front')]);
      expect(diff(after((c) => ((c['Config'] as Map)['Env'] as List).remove('USER_SET=1'))), [contains('USER_SET')]);
      expect(diff(after((c) => ((c['Config'] as Map)['Labels'] as Map).remove('mine'))), [contains('mine')]);
    });
    test('the restart policy is none: it is given to the new one later', () {
      final before = web();
      ((before['HostConfig'] as Map)['RestartPolicy'] as Map)['Name'] = 'unless-stopped';
      (before['State'] as Map)['Running'] = false;
      final now = after((c) => ((c['HostConfig'] as Map)['RestartPolicy'] as Map)['Name'] = 'no');
      expect(differences(before: before, after: now, sent: body(before), newImage: v2), isEmpty);
    });
    test('a value is never shown, it can be a password', () {
      final d = diff(after((c) => ((c['Config'] as Map)['Env'] as List)
        ..remove('USER_SET=1')
        ..add('USER_SET=secret')));
      expect(d.single, isNot(contains('secret')));
    });
  });
}
