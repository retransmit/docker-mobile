import 'package:docker_mobile/src/compose/compose_file.dart';
import 'package:flutter_test/flutter_test.dart';

String _service(String settings) => 'services:\n  a:\n    image: x\n    ${settings.replaceAll('\n', '\n    ')}\n';

void main() {
  /// The settings go under service `a` from line 4 on.
  /// B is a variable that was left blank.
  void bad(String settings, String text, {int line = 4}) => test('stops at ${settings.replaceAll('\n', ' | ')}', () {
        final file = readCompose(_service(settings), name: 's', variables: {'B': ''});
        expect(file.problems.map((p) => '$p').join('\n'), contains('Line $line: '), reason: settings);
        expect(file.problems.map((p) => p.text).join('\n'), contains(text), reason: settings);
      });

  bad('foo: 1', 'does not support "a: foo"');
  bad('restart: always\ngpus: all', 'does not support "a: gpus"', line: 5);
  bad('healthcheck:\n  test: x\n  what: 1', 'healthcheck: what', line: 6);
  bad('deploy: {replicas: 2}', 'deploy: replicas');
  bad('deploy: {resources: {reservations: {devices: []}}}', 'resources: reservations');
  bad('volumes: [{type: bind, source: /a, target: /b, bind: {foo: 1}}]', 'bind: foo');
  bad('networks: {default: {foo: 1}}', 'default: foo');
  bad('ports: 80', 'has to be a list');
  bad('ports: ["8080:abc"]', 'not a port');
  bad('ports: ["80:80:80"]', 'not a port');
  bad('ports: ["3000-3002:80-81"]', 'not of the same size');
  bad('ports: ["80:80/icmp"]', 'tcp, udp or sctp');
  bad('ports: ["70000:80"]', 'not a port');
  bad('ports: [{published: 80}]', 'no "target"');
  bad('environment: {A: [1]}', 'has to be a text');
  bad('environment: {A: 2020-01-01}', 'in quotes');
  bad('environment: 5', 'a list or a group');
  bad('environment: ["=x"]', 'name is missing');
  bad('command: echo a; b', 'only a shell understands');
  bad('command: a && b', 'only a shell understands');
  bad('command: a "b', 'not closed');
  bad('user: 1.5', 'in quotes');
  bad('restart: sometimes', 'has to be no, always');
  bad('privileged: maybe', 'true or false');
  bad('stop_grace_period: 30', 'a time such as');
  bad('mem_limit: lots', 'a size such as');
  bad('cpus: x', 'a number');
  bad('mem_limit: 1g\ndeploy: {resources: {limits: {memory: 2g}}}', 'two places', line: 5);
  bad('volumes: ["~/x:/x"]', 'instead of ~');
  bad('volumes: ["nope:/x"]', 'The volume "nope" is not');
  bad('volumes: ["/a:b"]', 'has to start with /');
  bad('volumes: ["d:/d"]', 'drive of Windows');
  bad('volumes: ["/a:/b:what"]', 'does not know the option');
  bad('volumes: ["/a:/b:ro:z"]', 'not a volume');
  bad('volumes: [{type: npipe, source: a, target: /b}]', 'bind, volume and tmpfs');
  bad('networks: [nope]', 'The network "nope" is not');
  bad('networks: [default]\nnetwork_mode: host', 'cannot go together', line: 5);
  bad('network_mode: service:nope', 'no other service "nope"');
  bad('network_mode: service:a', 'no other service');
  bad('depends_on: [nope]', 'no service "nope"');
  bad('depends_on: {a: {condition: maybe}}', 'does not know this condition');
  bad('depends_on: [a]', 'wait for each other', line: 2);
  bad('devices: ["nvidia.com/gpu=all"]', 'not a device');
  bad('security_opt: ["seccomp:./x.json"]', 'seccomp file');
  bad('extra_hosts: [what]', 'not a host');
  bad('container_name: a b', 'not allowed');
  bad('ulimits: {nofile: {soft: 1}}', '"soft" and "hard"');
  bad('healthcheck: {test: [curl]}', 'CMD, CMD-SHELL');
  bad('tty: 5', 'true or false');
  bad(r'environment: {A: "5$ x"}', r'written $$');
  bad('image: y', 'there twice');
  bad('restart: on-failure:99999999999999999999', 'too big');
  bad('cpus: "NaN"', 'a number');
  bad('cpus: 1e999', 'a number');
  bad('mem_limit: 99999999999g', 'too big');
  bad('mem_limit: "${'9' * 400}"', 'too big');
  bad('stop_grace_period: ${'9' * 400}s', 'too big');
  bad('command: a (b)', 'only a shell understands');
  bad(r'command: a `b', 'not closed');
  bad(r'command: a b\', r'ends with a \');
  bad('devices: ["/dev/x:rwm"]', 'not a device');
  bad('volumes: [{type: tmpfs, target: /t, tmpfs: {mode: "01777"}}]', 'without quotes');
  bad(r'environment: ["A=${B:?told}"]', 'must not be empty');

  void broken(String what, String text, String message, {int? line}) => test('stops at $what', () {
        final file = readCompose(text, name: 's');
        expect(file.problems, isNotEmpty);
        expect(file.problems.first.text, contains(message));
        if (line != null) expect(file.problems.first.line, line);
      });

  broken('nothing', '', 'not a Compose file');
  broken('a plain text', 'hello', 'not a Compose file');
  broken('no services', 'version: "3"', 'no services');
  broken('empty services', 'services:\n', 'no services');
  broken('an unknown top setting', 'services: {a: {image: x}}\nsecrets: {a: {file: b}}', 'does not support "secrets"', line: 2);
  broken('tabs', 'services:\n\ta: 1', 'not valid YAML', line: 2);
  broken('an unknown anchor', 'services:\n  a: *x', 'not set anywhere', line: 2);
  broken('no image', 'services:\n  a: {restart: always}', 'has no image', line: 2);
  broken('build alone', 'services:\n  a:\n    build: .', 'the app cannot do', line: 3);
  broken('a list of services', 'services: [a]', 'has to be a group');
  broken('a service that is nothing', 'services:\n  a:\n', 'has no image');
  broken('a circle', 'services:\n  a: {image: x, depends_on: [b]}\n  b: {image: x, network_mode: "service:a"}', 'wait for each other: a, b');
  broken('too long a text', 'x' * (kMaxComposeBytes + 1), 'too long');
  broken('anchors that blow up', [
    'x-0: &a0 [1,1,1,1,1,1,1,1,1,1]',
    for (var i = 1; i < 9; i++) 'x-$i: &a$i [${List.filled(10, '*a${i - 1}').join(',')}]',
  ].join('\n'), 'too big');
  broken('groups used as names', ['x-a: &a0 [1]', for (var i = 1; i < 12; i++) 'x-$i: &a$i [${List.filled(10, '*a${i - 1}').join(',')}]', 'x-z:', '  ? *a11', '  : 1'].join('\n'),
      'a list or a group');
  broken('deep nesting', '${'[' * 5000}${']' * 5000}', '');
  broken('an unknown volume driver setting', 'services: {a: {image: x}}\nvolumes: {v: {foo: 1}}', 'v: foo');

  for (final kind in ['networks', 'volumes']) {
    for (final name in [r'x/../../containers/abc', r'x HTTP/1.1\r\nHost: y', 'a?b=c', '-x', 'a:b', '']) {
      for (final external in ['', ', external: true']) {
        test('$kind cannot be called "$name"$external', () {
          final file = readCompose('services: {a: {image: x}}\n$kind: {k: {name: "$name"$external}}', name: 's');
          expect(file.problems.single.text, contains('This name is not allowed'));
        });
      }
    }
    test('$kind cannot have such a name as their key either', () {
      final file = readCompose('services: {a: {image: x}}\n$kind: {"a/b": {external: true}}', name: 's');
      expect(file.problems.single.text, contains('This name is not allowed'));
    });
  }

  for (final options in ['type: tmpfs, o: bind, device: etc', 'type: ext4, device: dev/sda1', 'type: none, o: bind, device: etc', 'device: etc', 'type: overlay, o: "lowerdir=etc", device: overlay', 'type: overlay, o: "lowerdir=/a:etc", device: overlay']) {
    test('a volume with $options needs the whole path', () {
      final file = readCompose('services: {a: {image: x}}\nvolumes: {k: {driver_opts: {$options}}}', name: 's');
      expect(file.problems.single.text, contains('start with /'));
    });
  }

  test('volumes in the network or in memory have no path of the server', () {
    for (final options in ['type: nfs, o: "addr=1.2.3.4,rw", device: ":/x"', 'type: cifs, device: "//nas/x"', 'type: tmpfs, device: tmpfs']) {
      expect(readCompose('services: {a: {image: x}}\nvolumes: {k: {driver_opts: {$options}}}', name: 's').problems, isEmpty, reason: options);
    }
    expect(readCompose('services: {a: {image: x}}\nvolumes: {k: {driver: other, driver_opts: {device: x}}}', name: 's').problems, isEmpty);
  });

  test('nothing of the file but names is in a problem', () {
    final file = readCompose('''
services:
  a:
    image: x
    environment: [1.5, {PASSWORD: secret-1}]
    mem_limit: secret-2
    restart: secret-3
    ports: [secret-4]
    volumes: ["secret-5"]
    command: "x 'secret-6"
    healthcheck: {interval: secret-7}
    user: [secret-8]
''', name: 's');
    expect(file.problems.length, greaterThan(6));
    expect(file.problems.join('\n'), isNot(contains('secret-')));
    expect(readCompose('a: "secret\n b: !!x secret').problems.join(), isNot(contains('secret')));
  });

  test('says what is still needed, in the order of the file', () {
    const text = r'''
services:
  a:
    image: x:${TAG}
    env_file: [one.env, {path: two.env, required: false}]
    environment: [LONE, "B=${PASS}", "C=${TAG}${X:-1}"]
    volumes: ["./d:/d"]
''';
    final file = readCompose(text);
    expect(file.needs.name, isTrue);
    expect(file.needs.folder, isTrue);
    expect(file.needs.variables, ['TAG', 'PASS', 'LONE']);
    expect(file.needs.usesVariables, isTrue);
    expect(file.needs.envFiles, ['one.env']);
    final filled = readCompose(text, name: 's', folder: '/srv/s/', variables: {'TAG': '1', 'PASS': ''}, envFiles: {'one.env': 'Q=1'});
    expect(filled.needs.variables, ['LONE']);
    expect(readCompose(text, name: 's', folder: '/s', variables: {'TAG': '1', 'PASS': '', 'LONE': 'x'}, envFiles: {'one.env': ''}).needs.isEmpty, isTrue);
    expect(filled.problems, isEmpty);
    expect(filled.services.single.host['Binds'], ['/srv/s/d:/d:rw']);
    expect(filled.services.single.body['Env'], ['Q=1', 'LONE', 'B=', 'C=11']);
  });

  test('knows when a .env file would count, also when every variable has a default', () {
    bool uses(String settings) => readCompose(_service(settings), name: 's').needs.usesVariables;
    expect(uses(r'environment: ["K=${SECRET:-changeme}"]'), isTrue);
    expect(uses('environment: [K]'), isTrue);
    expect(uses(r'environment: ["K=$$X"]'), isFalse);
  });

  test('a value can make a path relative, or name another file', () {
    const text = 'services: {a: {image: x, volumes: ["\${LOC}:/d"], env_file: "\${STAGE}.env"}}';
    final file = readCompose(text, name: 's', variables: {'LOC': './library', 'STAGE': 'prod'});
    expect(file.needs.folder, isTrue);
    expect(file.needs.envFiles, ['prod.env']);
  });

  test('numbers are written as Go writes them', () {
    final env = readCompose(_service('environment: {A: .5, B: 5., D: +5, E: 0.00001, F: 0.0001, G: 1e-7, H: 1234567.0, I: 12345678901234567890, J: 1e21, K: 123456789012345678901234567890}'), name: 's')
        .services.single.body['Env'];
    expect(env, ['A=0.5', 'B=5', 'D=5', 'E=1e-05', 'F=0.0001', 'G=1e-07', 'H=1.234567e+06', 'I=12345678901234567890', 'J=1e+21', 'K=1.2345678901234568e+29']);
  });

  test('a folder has to be a whole path, and .. stays inside of it', () {
    expect(readCompose(_service('volumes: ["./d:/d"]'), name: 's', folder: 'srv').problems.single.text, contains('start with /'));
    expect(readCompose(_service('volumes: ["../../../d:/d"]'), name: 's', folder: '/srv/s').services.single.host['Binds'], ['/d:/d:rw']);
  });

  test('a stack name has to follow the rule', () {
    expect(readCompose(_service('tty: true'), name: 'My Stack').problems.single.text, contains('small letters'));
    expect(readCompose('name: A\n${_service('tty: true')}').problems.single.line, 1);
    expect(readCompose('name: a\n${_service('tty: true')}', name: 'b').name, 'b');
  });

  test('a mistake in an env file names it and its line', () {
    final file = readCompose(_service('env_file: one.env'), name: 's', envFiles: {'one.env': 'A=1\nB="x'});
    expect(file.problems.single.text, 'In the text of one.env, line 2: The closing quote is missing');
  });

  test('services come after what they wait for', () {
    final file = readCompose('services:\n  a: {image: x, depends_on: [b]}\n  b: {image: x, network_mode: "service:c"}\n  c: {image: x}', name: 's');
    expect(file.services.map((s) => s.name), ['c', 'b', 'a']);
  });
}
