import 'dart:math';

import 'variables.dart';
import 'yaml_node.dart';

export 'yaml_node.dart' show Problem;

/// More text than this is not a Compose file.
const kMaxComposeBytes = 256 * 1024;

/// A service that another one waits for.
class Dependency {
  /// `service_started`, `service_healthy` or `service_completed_successfully`.
  final String condition;
  final bool restart, required;
  const Dependency({this.condition = 'service_started', this.restart = false, this.required = true});
}

/// A network or a volume the services use.
class ComposeResource {
  /// What the file calls it, and what Docker does.
  final String key, name;

  /// It has to be there already.
  final bool external;
  final int line;

  /// For Docker's create, without the labels of Compose.
  final Map<String, dynamic> body;

  /// The folders or disks of the server that a volume really is.
  final List<String> hostPaths;
  const ComposeResource(
      {required this.key, required this.name, required this.external, required this.line, required this.body, this.hostPaths = const []});
}

/// A folder or file of the server that a service gets.
class HostPath {
  final String path, target;
  final int line;
  final bool readOnly;
  const HostPath(this.path, this.target, this.line, {this.readOnly = false});
}

class ComposeService {
  final String name, image, containerName;
  final int line;

  /// It says how to build the image, which the app cannot.
  final bool hasBuild;

  /// For Docker's create, without the labels of Compose and without
  /// networks. `service:NAME` still stands for a container not made yet.
  final Map<String, dynamic> body;

  /// Docker's name of each network to its settings, the main one first.
  final Map<String, Map<String, dynamic>> networks;
  final Map<String, Dependency> dependsOn;
  final List<HostPath> hostPaths;
  const ComposeService({
    required this.name,
    required this.image,
    required this.containerName,
    required this.line,
    required this.hasBuild,
    required this.body,
    required this.networks,
    required this.dependsOn,
    required this.hostPaths,
  });

  Map<String, dynamic> get host => body['HostConfig'] as Map<String, dynamic>;
}

/// What is still to be asked before the file can be used.
class ComposeNeeds {
  final bool name, folder;

  /// Variables without a value, in the order of the file.
  final List<String> variables;

  /// The paths of env files whose text the app does not have.
  final List<String> envFiles;

  /// The file uses variables at all, also those that have a default: a .env
  /// file would count.
  final bool usesVariables;
  const ComposeNeeds(
      {this.name = false, this.folder = false, this.variables = const [], this.envFiles = const [], this.usesVariables = false});

  bool get isEmpty => !name && !folder && variables.isEmpty && envFiles.isEmpty;
}

class ComposeFile {
  /// The name of the stack; empty when there is none yet.
  final String name;
  final String? folder;
  final List<ComposeService> services;

  /// Only those that a service uses, as Compose does it.
  final List<ComposeResource> networks, volumes;
  final List<Problem> problems;
  final ComposeNeeds needs;
  const ComposeFile({
    required this.name,
    this.folder,
    this.services = const [],
    this.networks = const [],
    this.volumes = const [],
    this.problems = const [],
    this.needs = const ComposeNeeds(),
  });
}

/// Reads [text] as Compose does. [name] goes before the name in the file.
/// Nothing is ever left out silently: what the app does not support is one of
/// the [ComposeFile.problems].
ComposeFile readCompose(
  String text, {
  String? name,
  String? folder,
  Map<String, String> variables = const {},
  Map<String, String> envFiles = const {},
}) =>
    _Reader(name, folder, variables, envFiles).read(text);

/// The rule for the name of a stack.
bool isStackName(String name) => RegExp(r'^[a-z0-9][a-z0-9_-]*$').hasMatch(name);

/// `/a/./b/../c` as `/a/c`.
String _tidy(String path) {
  final parts = <String>[];
  for (final part in path.split('/')) {
    if (part == '..') {
      if (parts.isNotEmpty) parts.removeLast();
    } else if (part.isNotEmpty && part != '.') {
      parts.add(part);
    }
  }
  return '/${parts.join('/')}';
}

const _serviceKeys = {
  'image', 'build', 'container_name', 'command', 'entrypoint', 'environment', 'env_file', 'ports', 'expose', 'volumes', //
  'networks', 'network_mode', 'restart', 'labels', 'depends_on', 'healthcheck', 'logging', 'devices', 'cap_add', 'cap_drop',
  'privileged', 'read_only', 'tmpfs', 'security_opt', 'user', 'working_dir', 'hostname', 'extra_hosts', 'dns', 'shm_size',
  'mem_limit', 'cpus', 'pids_limit', 'deploy', 'ulimits', 'sysctls', 'pid', 'ipc', 'init', 'tty', 'stdin_open',
  'stop_grace_period', 'stop_signal', 'group_add',
};

/// A value of a form that Compose would not take; already told as a problem.
class _Bad implements Exception {}

class _Reader {
  final String? _givenName;
  String? _folder;
  final Map<String, String> _variables, _envFiles;
  _Reader(this._givenName, this._folder, this._variables, this._envFiles);

  final _problems = <Problem>[];
  final _missing = <String>{}, _missingEnvFiles = <String>{};
  bool _needsFolder = false, _usesVariables = false;
  String _name = '';
  final _networks = <String, ComposeResource>{}, _volumes = <String, ComposeResource>{};
  /// Those of the file with a mistake in them, which is told already.
  final _broken = <String>{};
  final _usedNetworks = <String>{}, _usedVolumes = <String>{};

  String? _look(String name) {
    _usesVariables = true;
    return _variables[name];
  }

  void _problem(int? line, String text) {
    if (!_problems.any((p) => p.line == line && p.text == text)) _problems.add(Problem(line, text));
  }

  Never _bad(Node node, String text) {
    _problem(node.line, text);
    throw _Bad();
  }

  /// Runs [read]; a bad value in it does not keep the rest from being read.
  void _try(void Function() read) {
    try {
      read();
    } on _Bad {
      // told already
    }
  }

  ComposeFile read(String text) {
    try {
      _readAll(text);
    } catch (_) {
      // Never the error itself: it can hold a value of the file.
      _problem(null, 'There is something in this file that the app cannot read');
    }
    return ComposeFile(
      name: _name,
      folder: _folder,
      services: _services,
      networks: [for (final n in _networks.values) if (_usedNetworks.contains(n.key)) n],
      volumes: [for (final v in _volumes.values) if (_usedVolumes.contains(v.key)) v],
      problems: _problems..sort((a, b) => (a.line ?? 0).compareTo(b.line ?? 0)),
      needs: ComposeNeeds(
        name: _name.isEmpty,
        folder: _needsFolder && _folder == null,
        variables: _missing.toList(),
        envFiles: _missingEnvFiles.toList(),
        usesVariables: _usesVariables,
      ),
    );
  }

  var _services = <ComposeService>[];

  void _readAll(String text) {
    if (text.length > kMaxComposeBytes) return _problem(null, 'This is too long for a Compose file');
    if (_folder?.trim() case final folder?) {
      if (folder.startsWith('/')) {
        _folder = _tidy(folder);
      } else {
        _folder = null;
        if (folder.isNotEmpty) _problem(null, 'The folder on the server has to start with /');
      }
    }
    final root = YamlReader(
      fillIn: (t) => fill(t, _look, missing: _missing.add),
      problem: _problem,
    ).read(text);
    if (root == null) return;
    if (root.value is! Map<String, Node>) return _problem(root.line, 'This is not a Compose file');
    final top = root.value as Map<String, Node>;
    for (final MapEntry(:key, :value) in top.entries) {
      if (const {'name', 'version', 'services', 'networks', 'volumes'}.contains(key) || key.startsWith('x-')) continue;
      _unknown(value, key);
    }
    final given = _givenName?.trim() ?? '';
    if (given.isNotEmpty) {
      _name = given;
    } else if (top['name'] case final node?) {
      _try(() => _name = _text(node, 'name') ?? '');
    }
    if (_name.isNotEmpty && !isStackName(_name)) {
      _problem(given.isEmpty ? top['name']?.line : null, 'The name of a stack has only small letters, digits, - and _, and starts with a letter or digit');
    }
    _try(() => _map(top['networks'], 'networks').forEach((k, n) {
          _broken.add('network $k');
          _try(() {
            _networks[k] = _network(k, n);
            _broken.remove('network $k');
          });
        }));
    _networks['default'] ??= ComposeResource(key: 'default', name: '${_name}_default', external: false, line: 1, body: {'Name': '${_name}_default'});
    _try(() => _map(top['volumes'], 'volumes').forEach((k, n) {
          _broken.add('volume $k');
          _try(() {
            _volumes[k] = _volume(k, n);
            _broken.remove('volume $k');
          });
        }));

    final services = top['services'];
    if (services == null || (services.value is Map && (services.value as Map).isEmpty) || services.value == null) {
      return _problem(services?.line ?? 1, 'There are no services in this file');
    }
    late final Map<String, Node> all;
    try {
      all = _map(services, 'services');
    } on _Bad {
      return;
    }
    for (final MapEntry(:key, :value) in all.entries) {
      _try(() => _services.add(_service(key, value, all.keys.toSet())));
    }
    if (_services.length == all.length) _sort();
  }

  /// Puts what others wait for first.
  void _sort() {
    final sorted = <ComposeService>[];
    while (sorted.length < _services.length) {
      final next = _services
          .where((s) => !sorted.contains(s) && s.dependsOn.keys.every((d) => sorted.any((p) => p.name == d) || !_services.any((p) => p.name == d)))
          .toList();
      if (next.isEmpty) {
        final left = _services.where((s) => !sorted.contains(s)).toList();
        return _problem(left.first.line, 'These wait for each other: ${left.map((s) => s.name).join(', ')}');
      }
      sorted.addAll(next);
    }
    _services = sorted;
  }

  void _unknown(Node node, String key) {
    final shown = key.length > 60 ? '${key.substring(0, 60)}...' : key;
    _problem(node.line, 'The app does not support "$shown"');
  }

  void _only(Map<String, Node> map, String within, Set<String> known) {
    for (final MapEntry(:key, :value) in map.entries) {
      if (!known.contains(key) && !key.startsWith('x-')) _unknown(value, '$within: $key');
    }
  }

  // The forms a value can have.

  Map<String, Node> _map(Node? node, String what) => switch (node?.value) {
        null => const {},
        final Map<String, Node> m => m,
        _ => _bad(node!, '"$what" has to be a group of settings'),
      };

  List<Node> _list(Node? node, String what) => switch (node?.value) {
        null => const [],
        final List<Node> l => l,
        _ => _bad(node!, '"$what" has to be a list'),
      };

  /// A text, or null when there is nothing. Whole numbers will do.
  String? _text(Node? node, String what) => switch (node?.value) {
        null => null,
        final String s => s,
        final int i => '$i',
        double() || BareDate() || bool() => _bad(node!, 'Put the value of "$what" in quotes'),
        _ => _bad(node!, '"$what" has to be a text'),
      };

  /// As in `environment`, where any plain value is taken.
  String? _anyText(Node node, String what) => switch (node.value) {
        List() || Map() => _bad(node, '"$what" has to be a text'),
        BareDate() => _bad(node, 'Put the value of "$what" in quotes'),
        final v => YamlReader.textOf(v) as String?,
      };

  List<String> _texts(Node? node, String what, {bool single = false}) => single && node?.value is! List
      ? [?_text(node, what)]
      : [for (final n in _list(node, what)) _text(n, what) ?? _bad(n, 'There is nothing here')];

  bool? _bool(Node? node, String what) => switch (node?.value) {
        null => null,
        final bool b => b,
        final String s when const {'true', 'yes', 'y', 'on', '1', 't'}.contains(s.toLowerCase()) => true,
        final String s when const {'false', 'no', 'n', 'off', '0', 'f'}.contains(s.toLowerCase()) => false,
        _ => _bad(node!, '"$what" has to be true or false'),
      };

  int? _int(Node? node, String what) => switch (node?.value) {
        null => null,
        final int i => i,
        final String s when int.tryParse(s) != null => int.parse(s),
        _ => _bad(node!, '"$what" has to be a whole number'),
      };

  /// Well below where numbers end, so that nothing wraps around.
  static const _most = 4e18;

  int? _size(Node? node, String what) {
    if (node == null || node.value == null) return null;
    if (node.value case final int i) return i;
    final m = node.value is String
        ? RegExp(r'^(\d+(?:\.\d+)?) ?([kmgtp]?)(?:i?b)?$', caseSensitive: false).firstMatch((node.value as String).trim())
        : null;
    if (m == null) _bad(node, '"$what" has to be a size such as 512m');
    final size = double.parse(m[1]!) * pow(1024, ' kmgtp'.indexOf(m[2]!.isEmpty ? ' ' : m[2]!.toLowerCase()));
    return size < _most ? size.toInt() : _bad(node, 'This number is too big');
  }

  /// In nanoseconds.
  int? _duration(Node? node, String what) {
    if (node == null || node.value == null) return null;
    final text = node.value is String ? node.value as String : '';
    if (text == '0') return 0;
    final part = RegExp(r'(\d+(?:\.\d+)?)(ns|us|ms|s|m|h|d|w)');
    if (!RegExp('^(?:${part.pattern})+\$').hasMatch(text)) _bad(node, '"$what" has to be a time such as 30s');
    const units = {'ns': 1, 'us': 1000, 'ms': 1000000, 's': 1000000000, 'm': 60000000000, 'h': 3600000000000, 'd': 86400000000000, 'w': 604800000000000};
    final time = part.allMatches(text).fold<double>(0, (sum, m) => sum + double.parse(m[1]!) * units[m[2]]!);
    return time < _most ? time.round() : _bad(node, 'This number is too big');
  }

  /// `{a: b}` or `[a=b]`. A name alone has null.
  Map<String, String?> _pairs(Node? node, String what) {
    final pairs = <String, String?>{};
    switch (node?.value) {
      case null:
        break;
      case final Map<String, Node> map:
        map.forEach((k, n) => pairs[k] = _anyText(n, k));
      case final List<Node> list:
        for (final n in list) {
          final text = _text(n, what) ?? _bad(n, 'There is nothing here');
          final at = text.indexOf('=');
          pairs[at < 0 ? text : text.substring(0, at)] = at < 0 ? null : text.substring(at + 1);
        }
      default:
        _bad(node!, '"$what" has to be a list or a group of settings');
    }
    if (pairs.containsKey('')) _bad(node!, 'A name is missing before the =');
    return pairs;
  }

  Map<String, String> _labels(Node? node) => _pairs(node, 'labels').map((k, v) => MapEntry(k, v ?? ''));

  /// The words of a command line.
  List<String>? _command(Node? node, String what) {
    if (node == null || node.value == null) return null;
    if (node.value is List) return _texts(node, what);
    final text = _text(node, what)!;
    final words = <String>[];
    var word = StringBuffer();
    var started = false;
    String? quote;
    for (var i = 0; i < text.length; i++) {
      final c = text[i];
      if (c == r'\' && quote != "'") {
        if (++i >= text.length) _bad(node, '"$what" ends with a \\');
        word.write(switch (text[i]) { 'n' => '\n', 't' => '\t', final other => other });
        started = true;
      } else if (quote == null && (c == '`' || text.startsWith(r'$(', i))) {
        // Kept as it is, spaces and all.
        final end = text.indexOf(c == '`' ? '`' : ')', i + 1);
        if (end < 0) _bad(node, 'A $c is not closed in "$what"');
        word.write(text.substring(i, end + 1));
        i = end;
        started = true;
      } else if (quote != null) {
        c == quote ? quote = null : word.write(c);
      } else if (c == '"' || c == "'") {
        quote = c;
        started = true;
      } else if (c.trim().isEmpty) {
        if (started) words.add('$word');
        word = StringBuffer();
        started = false;
      } else if (';&|<>()'.contains(c)) {
        // Compose drops everything from here on without a word.
        _bad(node, '"$what" has a $c in it, which only a shell understands. Write it as sh -c "..."');
      } else {
        word.write(c);
        started = true;
      }
    }
    if (quote != null) _bad(node, 'A quote is not closed in "$what"');
    if (started) words.add('$word');
    return words;
  }

  String _hostPath(Node node, String path) {
    if (path.startsWith('~')) _bad(node, 'Write the whole path instead of ~, because the app does not know whose home is meant');
    if (path.startsWith('/')) return _tidy(path);
    _needsFolder = true;
    return _tidy('${_folder ?? ''}/$path');
  }

  // Networks and volumes.

  (bool, String?) _external(Map<String, Node> map) {
    final node = map['external'];
    if (node?.value is Map) return (true, _text((node!.value as Map<String, Node>)['name'], 'name'));
    return (_bool(node, 'external') ?? false, null);
  }

  /// Docker's own rule. A name goes into the address of a request, too.
  String _allowed(Node node, String name) {
    // Before the stack has a name, its place is empty.
    if (RegExp(r'^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$').hasMatch(name) && (!name.startsWith('_') || _name.isEmpty)) return name;
    _bad(node, 'This name is not allowed. It has only letters, digits, - _ and .');
  }

  ComposeResource _network(String key, Node node) {
    final map = _map(node, key);
    _only(map, key, const {'name', 'external', 'driver', 'driver_opts', 'internal', 'attachable', 'enable_ipv6', 'ipam', 'labels'});
    final (external, oldName) = _external(map);
    final name = _allowed(node, oldName ?? _text(map['name'], 'name') ?? (external ? key : '${_name}_$key'));
    final ipam = _map(map['ipam'], 'ipam');
    _only(ipam, 'ipam', const {'driver', 'config', 'options'});
    final config = [
      for (final n in _list(ipam['config'], 'config'))
        () {
          final c = _map(n, 'config');
          _only(c, 'config', const {'subnet', 'gateway', 'ip_range', 'aux_addresses'});
          return {
            'Subnet': ?_text(c['subnet'], 'subnet'),
            'Gateway': ?_text(c['gateway'], 'gateway'),
            'IPRange': ?_text(c['ip_range'], 'ip_range'),
            if (c['aux_addresses'] != null) 'AuxiliaryAddresses': _labels(c['aux_addresses']),
          };
        }(),
    ];
    return ComposeResource(key: key, name: name, external: external, line: node.line, body: {
      'Name': name,
      'Driver': ?_text(map['driver'], 'driver'),
      if (map['driver_opts'] != null) 'Options': _labels(map['driver_opts']),
      'Internal': ?_bool(map['internal'], 'internal'),
      'Attachable': ?_bool(map['attachable'], 'attachable'),
      'EnableIPv6': ?_bool(map['enable_ipv6'], 'enable_ipv6'),
      if (ipam.isNotEmpty)
        'IPAM': {
          'Driver': _text(ipam['driver'], 'driver') ?? 'default',
          if (config.isNotEmpty) 'Config': config,
          if (ipam['options'] != null) 'Options': _labels(ipam['options']),
        },
      'Labels': _labels(map['labels']),
    });
  }

  ComposeResource _volume(String key, Node node) {
    final map = _map(node, key);
    _only(map, key, const {'name', 'external', 'driver', 'driver_opts', 'labels'});
    final (external, oldName) = _external(map);
    final name = _allowed(node, oldName ?? _text(map['name'], 'name') ?? (external ? key : '${_name}_$key'));
    final options = _labels(map['driver_opts']);
    final device = options['device'] ?? '', how = (options['o'] ?? '').split(',').map((o) => o.trim()).toList();
    final dirs = [
      for (final o in how)
        if (RegExp(r'^(lower|upper|work|data)dir\+?=').hasMatch(o)) ...o.substring(o.indexOf('=') + 1).split(':').where((d) => d.isNotEmpty),
    ];
    final local = const {null, '', 'local'}.contains(_text(map['driver'], 'driver'));
    // With bind, Linux takes the folder and does not look at the type.
    final bind = how.contains('bind') || how.contains('rbind');
    final elsewhere = !bind && const {'nfs', 'nfs4', 'cifs', 'smb3', 'tmpfs', 'overlay'}.contains(options['type']);
    // Compose hands these on as they are. Docker does not find them, or finds
    // something else than one would think.
    if (local && (device.isNotEmpty && !elsewhere && !device.startsWith('/') || dirs.any((d) => !d.startsWith('/')))) {
      _bad(map['driver_opts']!, 'The folders and devices under "driver_opts" have to start with /');
    }
    // Whatever kind of mount it is: these come from the server itself.
    final paths = [
      if (device.startsWith('/') && (bind || options['type'] != 'cifs' && options['type'] != 'smb3')) _tidy(device),
      for (final dir in dirs) _tidy(dir),
    ];
    return ComposeResource(key: key, name: name, external: external, line: node.line, hostPaths: paths, body: {
      'Name': name,
      'Driver': ?_text(map['driver'], 'driver'),
      if (map['driver_opts'] != null) 'DriverOpts': options,
      'Labels': _labels(map['labels']),
    });
  }

  // A service.

  ComposeService _service(String name, Node node, Set<String> all) {
    if (!RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(name)) _bad(node, 'This name of a service has a character in it that is not allowed');
    final map = _map(node, name);
    _only(map, name, _serviceKeys);
    final host = <String, dynamic>{};
    final body = <String, dynamic>{};
    final deps = <String, Dependency>{};
    final hostPaths = <HostPath>[];
    void put(Map<String, dynamic> into, String key, Object? value) {
      if (value != null) into[key] = value;
    }

    final hasBuild = map['build']?.value != null;
    var image = '';
    _try(() => image = _text(map['image'], 'image')?.trim() ?? '');
    if (image.isEmpty && map['image']?.value is! double) {
      _problem(map['build']?.line ?? node.line,
          hasBuild ? '$name has to be built, which the app cannot do. Build it on the server and name it under "image"' : '$name has no image');
    }
    body['Image'] = image;

    var containerName = '$_name-$name-1';
    _try(() {
      final own = _text(map['container_name'], 'container_name');
      if (own == null) return;
      if (!RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_.-]+$').hasMatch(own)) _bad(map['container_name']!, 'This name for a container is not allowed');
      containerName = own;
    });

    _try(() => put(body, 'Cmd', _command(map['command'], 'command')));
    _try(() => put(body, 'Entrypoint', _command(map['entrypoint'], 'entrypoint')));
    _try(() {
      final env = _environment(map);
      if (env.isNotEmpty) body['Env'] = [for (final e in env.entries) e.value == null ? e.key : '${e.key}=${e.value}'];
    });
    _try(() => body['Labels'] = _labels(map['labels']));
    for (final (key, field) in const [('user', 'User'), ('working_dir', 'WorkingDir'), ('hostname', 'Hostname'), ('stop_signal', 'StopSignal')]) {
      _try(() => put(body, field, _text(map[key], key)));
    }
    _try(() => put(body, 'Tty', _bool(map['tty'], 'tty')));
    _try(() => put(body, 'OpenStdin', _bool(map['stdin_open'], 'stdin_open')));
    _try(() {
      final grace = _duration(map['stop_grace_period'], 'stop_grace_period');
      if (grace != null) body['StopTimeout'] = grace ~/ 1000000000;
    });
    _try(() => put(body, 'Healthcheck', _healthcheck(map['healthcheck'])));

    _try(() => put(host, 'RestartPolicy', _restart(map['restart'])));
    _try(() => _ports(map, body, host));
    _try(() => _mounts(map['volumes'], host, hostPaths));
    for (final (key, field) in const [('privileged', 'Privileged'), ('read_only', 'ReadonlyRootfs'), ('init', 'Init')]) {
      _try(() => put(host, field, _bool(map[key], key)));
    }
    for (final (key, field) in const [('cap_add', 'CapAdd'), ('cap_drop', 'CapDrop')]) {
      _try(() {
        final caps = _texts(map[key], key).map((c) => c.toUpperCase()).map((c) => c == 'ALL' || c.startsWith('CAP_') ? c : 'CAP_$c').toList();
        if (caps.isNotEmpty) host[field] = caps;
      });
    }
    _try(() {
      final options = _texts(map['security_opt'], 'security_opt');
      if (options.any((o) => RegExp(r'^seccomp[=:](?!unconfined$|builtin$)').hasMatch(o))) {
        _bad(map['security_opt']!, 'The app cannot read the seccomp file of the server');
      }
      if (options.isNotEmpty) host['SecurityOpt'] = options;
    });
    _try(() {
      final dns = _texts(map['dns'], 'dns', single: true);
      if (dns.isNotEmpty) host['Dns'] = dns;
    });
    _try(() {
      final groups = _texts(map['group_add'], 'group_add');
      if (groups.isNotEmpty) host['GroupAdd'] = groups;
    });
    _try(() {
      final tmpfs = _texts(map['tmpfs'], 'tmpfs', single: true);
      if (tmpfs.isEmpty) return;
      host['Tmpfs'] = {
        for (final t in tmpfs) t.split(':').first: t.contains(':') ? t.substring(t.indexOf(':') + 1) : '',
      };
    });
    _try(() => _extraHosts(map['extra_hosts'], host));
    _try(() => _devices(map['devices'], host));
    _try(() {
      if (map['sysctls'] != null) host['Sysctls'] = _labels(map['sysctls']);
    });
    _try(() => _ulimits(map['ulimits'], host));
    _try(() {
      final logging = _map(map['logging'], 'logging');
      _only(logging, 'logging', const {'driver', 'options'});
      if (logging.isEmpty) return;
      host['LogConfig'] = {
        'Type': _text(logging['driver'], 'driver') ?? '',
        'Config': _labels(logging['options']),
      };
    });
    _limits(map, host);
    _try(() => put(host, 'ShmSize', _size(map['shm_size'], 'shm_size')));

    _try(() => _dependsOn(map['depends_on'], name, all, deps));
    for (final (key, field) in const [('pid', 'PidMode'), ('ipc', 'IpcMode')]) {
      _try(() => put(host, field, _mode(map[key], key, name, all, deps)));
    }
    var networks = const <String, Map<String, dynamic>>{};
    _try(() {
      final mode = _mode(map['network_mode'], 'network_mode', name, all, deps);
      if (mode != null) {
        if (map['networks']?.value != null) _bad(map['network_mode']!, '"network_mode" and "networks" cannot go together');
        host['NetworkMode'] = mode;
      } else {
        networks = _attached(map['networks'], name, containerName);
        host['NetworkMode'] = networks.keys.first;
      }
    });
    body['HostConfig'] = host;
    return ComposeService(
      name: name,
      image: image,
      containerName: containerName,
      line: node.line,
      hasBuild: hasBuild,
      body: body,
      networks: networks,
      dependsOn: deps,
      hostPaths: hostPaths,
    );
  }

  Map<String, String?> _environment(Map<String, Node> map) {
    // Compose takes these from the .env file.
    String? ask(String name) {
      final value = _look(name);
      if (value == null) _missing.add(name);
      return value;
    }

    final own = _pairs(map['environment'], 'environment').map((k, v) => MapEntry(k, v ?? ask(k)));
    final env = <String, String?>{};
    final files = map['env_file'];
    final entries = files?.value is List ? files!.value as List<Node> : [?files];
    for (final n in entries) {
      final file = n.value is Map ? _map(n, 'env_file') : null;
      if (file != null) _only(file, 'env_file', const {'path', 'required'});
      final path = _text(file == null ? n : file['path'], 'env_file');
      if (path == null) continue;
      final text = _envFiles[path];
      if (text == null) {
        if (_bool(file?['required'], 'required') ?? true) _missingEnvFiles.add(path);
        continue;
      }
      try {
        // A name alone counts only if it has a value from elsewhere.
        env.addAll({...parseEnvFile(text, look: (name) => _look(name) ?? own[name], missing: _missing.add)}..removeWhere((_, v) => v == null));
      } on ComposeError catch (e) {
        _problem(n.line, 'In the text of $path, line ${e.line ?? 1}: ${e.text}');
      }
    }
    return env..addAll(own);
  }

  Map<String, dynamic>? _healthcheck(Node? node) {
    final map = _map(node, 'healthcheck');
    if (map.isEmpty) return null;
    _only(map, 'healthcheck', const {'test', 'interval', 'timeout', 'retries', 'start_period', 'start_interval', 'disable'});
    if (_bool(map['disable'], 'disable') ?? false) return {'Test': ['NONE']};
    final test = map['test'];
    List<String>? words;
    if (test?.value is List) {
      words = _texts(test, 'test');
      if (words.isEmpty || !const {'NONE', 'CMD', 'CMD-SHELL'}.contains(words.first)) _bad(test!, '"test" has to start with CMD, CMD-SHELL or NONE');
    } else if (_text(test, 'test') case final line?) {
      words = ['CMD-SHELL', line];
    }
    return {
      'Test': ?words,
      'Interval': ?_duration(map['interval'], 'interval'),
      'Timeout': ?_duration(map['timeout'], 'timeout'),
      'Retries': ?_int(map['retries'], 'retries'),
      'StartPeriod': ?_duration(map['start_period'], 'start_period'),
      'StartInterval': ?_duration(map['start_interval'], 'start_interval'),
    };
  }

  Map<String, dynamic>? _restart(Node? node) {
    final text = node?.value == false ? 'no' : _text(node, 'restart');
    if (text == null || text.isEmpty) return null;
    final m = RegExp(r'^(no|always|unless-stopped|on-failure(?::(\d+))?)$').firstMatch(text);
    if (m == null) _bad(node!, '"restart" has to be no, always, unless-stopped or on-failure');
    return {
      'Name': text.split(':').first,
      if (m[2] != null) 'MaximumRetryCount': int.tryParse(m[2]!) ?? _bad(node!, 'This number is too big'),
    };
  }

  /// `80` or `80-82`.
  (int, int) _range(Node node, String text) {
    final m = RegExp(r'^(\d{1,5})(?:-(\d{1,5}))?$').firstMatch(text);
    final from = m == null ? -1 : int.parse(m[1]!), to = m == null ? -1 : int.parse(m[2] ?? m[1]!);
    if (from < 0 || to > 65535 || from > to) _bad(node, 'This is not a port, or not a range of ports');
    return (from, to);
  }

  void _ports(Map<String, Node> map, Map<String, dynamic> body, Map<String, dynamic> host) {
    final exposed = <String, dynamic>{};
    final bindings = <String, List<Map<String, String>>>{};
    void bind(int target, String protocol, String ip, String published) {
      final key = '$target/$protocol';
      exposed[key] = const <String, dynamic>{};
      final all = bindings[key] ??= [];
      if (!all.any((b) => b['HostIp'] == (ip.isEmpty ? null : ip) && b['HostPort'] == published)) {
        all.add({if (ip.isNotEmpty) 'HostIp': ip, 'HostPort': published});
      }
    }

    String protocolOf(Node n, String text) => const {'tcp', 'udp', 'sctp'}.contains(text) ? text : _bad(n, 'The protocol of a port is tcp, udp or sctp');

    for (final n in _list(map['expose'], 'expose')) {
      final [ports, ...more] = (_text(n, 'expose') ?? '').split('/');
      final (from, to) = _range(n, ports);
      for (var p = from; p <= to; p++) {
        exposed['$p/${protocolOf(n, more.firstOrNull ?? 'tcp')}'] = const <String, dynamic>{};
      }
    }
    for (final n in _list(map['ports'], 'ports')) {
      _try(() {
        if (n.value is Map) {
          final port = _map(n, 'ports');
          _only(port, 'ports', const {'target', 'published', 'protocol', 'host_ip', 'mode', 'name', 'app_protocol'});
          final target = _int(port['target'], 'target') ?? _bad(n, 'This port has no "target"');
          final published = _text(port['published'], 'published') ?? '';
          if (published.isNotEmpty) _range(port['published']!, published);
          return bind(target, protocolOf(n, _text(port['protocol'], 'protocol') ?? 'tcp'), _text(port['host_ip'], 'host_ip') ?? '', published);
        }
        final m = RegExp(r'^(?:(?:\[([0-9a-fA-F:.]+)\]|(\d{1,3}(?:\.\d{1,3}){3})):)?(?:([\d-]*):)?([\d-]+)(?:/(\w+))?$').firstMatch(_text(n, 'ports') ?? '');
        if (m == null) _bad(n, 'This is not a port the way Compose writes them, such as "8080:80"');
        final ip = m[1] ?? m[2] ?? '', outside = m[3] ?? '', protocol = protocolOf(n, (m[5] ?? 'tcp').toLowerCase());
        final (from, to) = _range(n, m[4]!);
        if (outside.isEmpty) {
          for (var p = from; p <= to; p++) {
            bind(p, protocol, ip, '');
          }
          return;
        }
        final (outFrom, outTo) = _range(n, outside);
        if (from == to) return bind(from, protocol, ip, outside);
        if (outTo - outFrom != to - from) _bad(n, 'These two ranges of ports are not of the same size');
        for (var i = 0; i <= to - from; i++) {
          bind(from + i, protocol, ip, '${outFrom + i}');
        }
      });
    }
    if (exposed.isNotEmpty) body['ExposedPorts'] = exposed;
    if (bindings.isNotEmpty) host['PortBindings'] = bindings;
  }

  static const _propagations = {'private', 'rprivate', 'shared', 'rshared', 'slave', 'rslave'};

  void _mounts(Node? node, Map<String, dynamic> host, List<HostPath> hostPaths) {
    final binds = <String>[];
    final mounts = <Map<String, dynamic>>[];

    void add(Node n, {
      required String type,
      required String target,
      String? source,
      bool readOnly = false,
      String? selinux,
      String? propagation,
      bool createHostPath = true,
      bool noCopy = false,
      String? subpath,
    }) {
      if (!target.startsWith('/')) _bad(n, 'The path inside the container has to start with /');
      if (type == 'bind') {
        final path = _hostPath(n, source!);
        hostPaths.add(HostPath(path, target, n.line, readOnly: readOnly));
        if (propagation == null && createHostPath) {
          binds.add('$path:$target:${[readOnly ? 'ro' : 'rw', ?selinux].join(',')}');
          return;
        }
        if (selinux != null) _bad(n, 'The app does not support these options of a mount together');
        mounts.add({
          'Type': 'bind', 'Source': path, 'Target': target, if (readOnly) 'ReadOnly': true, //
          if (createHostPath || propagation != null)
            'BindOptions': {if (createHostPath) 'CreateMountpoint': true, 'Propagation': ?propagation},
        });
        return;
      }
      String? name;
      if (source != null) {
        if (_broken.contains('volume $source')) throw _Bad();
        final volume = _volumes[source] ?? _bad(n, 'The volume "$source" is not in the list of volumes at the end of the file');
        _usedVolumes.add(source);
        name = volume.name;
        hostPaths.addAll([for (final path in volume.hostPaths) HostPath(path, target, n.line, readOnly: readOnly)]);
        if (!noCopy && subpath == null) {
          binds.add('$name:$target:${[readOnly ? 'ro' : 'rw', ?selinux].join(',')}');
          return;
        }
      }
      mounts.add({
        'Type': 'volume', 'Source': ?name, 'Target': target, if (readOnly) 'ReadOnly': true, //
        if (noCopy || subpath != null) 'VolumeOptions': {if (noCopy) 'NoCopy': true, 'Subpath': ?subpath},
      });
    }

    for (final n in _list(node, 'volumes')) {
      _try(() {
        if (n.value is! Map) {
          final parts = (_text(n, 'volumes') ?? '').split(':');
          if (parts.length > 3 || parts.any((p) => p.isEmpty)) _bad(n, 'This is not a volume the way Compose writes them, such as "./data:/data"');
          if (parts.length == 1) return add(n, type: 'volume', target: parts[0]);
          if (RegExp(r'^[A-Za-z]$').hasMatch(parts[0])) _bad(n, 'Compose takes a single letter here for a drive of Windows. Give the volume a longer name');
          final options = parts.length == 3 ? parts[2].split(',') : const <String>[];
          String? selinux, propagation;
          var readOnly = false, noCopy = false;
          for (final o in options) {
            switch (o) {
              case 'ro':
                readOnly = true;
              case 'rw' || 'cached' || 'delegated' || 'consistent':
                break;
              case 'z' || 'Z':
                selinux = o;
              case 'nocopy':
                noCopy = true;
              case _ when _propagations.contains(o):
                propagation = o;
              default:
                _bad(n, 'The app does not know the option after the last : here');
            }
          }
          final isPath = RegExp(r'^[/.~]').hasMatch(parts[0]);
          return add(n, type: isPath ? 'bind' : 'volume', source: parts[0], target: parts[1],
              readOnly: readOnly, selinux: selinux, propagation: propagation, noCopy: noCopy);
        }
        final m = _map(n, 'volumes');
        _only(m, 'volumes', const {'type', 'source', 'target', 'read_only', 'bind', 'volume', 'tmpfs'});
        final type = _text(m['type'], 'type');
        final target = _text(m['target'], 'target') ?? _bad(n, 'This volume has no "target"');
        final source = _text(m['source'], 'source');
        final readOnly = _bool(m['read_only'], 'read_only') ?? false;
        final bind = _map(m['bind'], 'bind'), volume = _map(m['volume'], 'volume'), tmpfs = _map(m['tmpfs'], 'tmpfs');
        _only(bind, 'bind', const {'propagation', 'create_host_path', 'selinux'});
        _only(volume, 'volume', const {'nocopy', 'subpath'});
        _only(tmpfs, 'tmpfs', const {'size', 'mode'});
        switch (type) {
          case 'bind':
            add(n, type: 'bind', source: source ?? _bad(n, 'This volume has no "source"'), target: target, readOnly: readOnly,
                propagation: _text(bind['propagation'], 'propagation'),
                selinux: _text(bind['selinux'], 'selinux'),
                createHostPath: _bool(bind['create_host_path'], 'create_host_path') ?? true);
          case 'volume':
            add(n, type: 'volume', source: source, target: target, readOnly: readOnly,
                noCopy: _bool(volume['nocopy'], 'nocopy') ?? false, subpath: _text(volume['subpath'], 'subpath'));
          case 'tmpfs':
            if (!target.startsWith('/')) _bad(n, 'The path inside the container has to start with /');
            if (tmpfs['mode']?.value is String) _bad(tmpfs['mode']!, 'Write "mode" without quotes');
            final size = _size(tmpfs['size'], 'size'), mode = _int(tmpfs['mode'], 'mode');
            mounts.add({
              'Type': 'tmpfs', 'Target': target, if (readOnly) 'ReadOnly': true, //
              if (size != null || mode != null) 'TmpfsOptions': {'SizeBytes': ?size, 'Mode': ?mode},
            });
          default:
            _bad(n, 'The app supports the types bind, volume and tmpfs here');
        }
      });
    }
    if (binds.isNotEmpty) host['Binds'] = binds;
    if (mounts.isNotEmpty) host['Mounts'] = mounts;
  }

  void _extraHosts(Node? node, Map<String, dynamic> host) {
    final hosts = <String>[];
    void add(Node n, String name, String ip) {
      if (name.isEmpty || ip.isEmpty) _bad(n, 'This is not a host the way Compose writes them, such as "name:1.2.3.4"');
      hosts.add('$name:${ip.replaceAll(RegExp(r'^\[|\]$'), '')}');
    }

    if (node?.value case final Map<String, Node> map) {
      map.forEach((name, n) => add(n, name, _text(n, name) ?? ''));
    } else {
      for (final n in _list(node, 'extra_hosts')) {
        final text = _text(n, 'extra_hosts') ?? '';
        final at = text.contains('=') ? text.indexOf('=') : text.indexOf(':');
        add(n, at < 0 ? '' : text.substring(0, at), text.substring(at + 1));
      }
    }
    if (hosts.isNotEmpty) host['ExtraHosts'] = hosts;
  }

  void _devices(Node? node, Map<String, dynamic> host) {
    final devices = <Map<String, String>>[];
    for (final n in _list(node, 'devices')) {
      final parts = (_text(n, 'devices') ?? '').split(':');
      final permissions = RegExp(r'^[rwm]+$');
      final allowed = parts.length > 2 ? parts[2] : 'rwm';
      final target = parts.length > 1 ? parts[1] : parts[0];
      if (parts.length > 3 || !parts[0].startsWith('/') || !target.startsWith('/') || !permissions.hasMatch(allowed)) {
        _bad(n, 'This is not a device the way Compose writes them, such as "/dev/dri:/dev/dri"');
      }
      devices.add({'PathOnHost': parts[0], 'PathInContainer': target, 'CgroupPermissions': allowed});
    }
    if (devices.isNotEmpty) host['Devices'] = devices;
  }

  void _ulimits(Node? node, Map<String, dynamic> host) {
    final limits = <Map<String, dynamic>>[];
    _map(node, 'ulimits').forEach((name, n) {
      if (n.value is Map) {
        final m = _map(n, name);
        _only(m, name, const {'soft', 'hard'});
        final soft = _int(m['soft'], 'soft'), hard = _int(m['hard'], 'hard');
        if (soft == null || hard == null) _bad(n, 'This limit needs "soft" and "hard"');
        limits.add({'Name': name, 'Soft': soft, 'Hard': hard});
      } else {
        final both = _int(n, name) ?? _bad(n, 'There is nothing here');
        limits.add({'Name': name, 'Soft': both, 'Hard': both});
      }
    });
    if (limits.isNotEmpty) host['Ulimits'] = limits;
  }

  void _limits(Map<String, Node> map, Map<String, dynamic> host) {
    void set(String field, int? value, Node? node, String what) {
      if (value == null) return;
      if (host[field] != null && host[field] != value) _bad(node!, '"$what" is set in two places, to different values');
      host[field] = value;
    }

    int? cpus(Node? node) {
      final value = switch (node?.value) {
        null => null,
        final num n => n.toDouble(),
        final String s when double.tryParse(s) != null => double.parse(s),
        _ => _bad(node!, '"cpus" has to be a number'),
      };
      if (value == null) return null;
      return value.isFinite && value >= 0 && value < 1e6 ? (value * 1e9).round() : _bad(node!, '"cpus" has to be a number');
    }

    _try(() => set('Memory', _size(map['mem_limit'], 'mem_limit'), map['mem_limit'], 'mem_limit'));
    _try(() => set('NanoCpus', cpus(map['cpus']), map['cpus'], 'cpus'));
    _try(() => set('PidsLimit', _int(map['pids_limit'], 'pids_limit'), map['pids_limit'], 'pids_limit'));
    _try(() {
      final deploy = _map(map['deploy'], 'deploy');
      _only(deploy, 'deploy', const {'resources'});
      final resources = _map(deploy['resources'], 'resources');
      _only(resources, 'resources', const {'limits'});
      final limits = _map(resources['limits'], 'limits');
      _only(limits, 'limits', const {'cpus', 'memory', 'pids'});
      set('Memory', _size(limits['memory'], 'memory'), limits['memory'], 'memory');
      set('NanoCpus', cpus(limits['cpus']), limits['cpus'], 'cpus');
      set('PidsLimit', _int(limits['pids'], 'pids'), limits['pids'], 'pids');
    });
  }

  void _dependsOn(Node? node, String name, Set<String> all, Map<String, Dependency> deps) {
    if (node?.value is List) {
      for (final n in _list(node, 'depends_on')) {
        final other = _text(n, 'depends_on') ?? '';
        if (!all.contains(other)) _bad(n, 'There is no service "$other"');
        deps[other] = const Dependency();
      }
      return;
    }
    _map(node, 'depends_on').forEach((other, n) {
      final m = _map(n, other);
      _only(m, 'depends_on', const {'condition', 'restart', 'required'});
      final required = _bool(m['required'], 'required') ?? true;
      if (!all.contains(other)) {
        if (required) _bad(n, 'There is no service "$other"');
        return;
      }
      final condition = _text(m['condition'], 'condition') ?? 'service_started';
      if (!const {'service_started', 'service_healthy', 'service_completed_successfully'}.contains(condition)) {
        _bad(m['condition']!, 'The app does not know this condition');
      }
      deps[other] = Dependency(condition: condition, restart: _bool(m['restart'], 'restart') ?? false, required: required);
    });
  }

  /// `network_mode`, `pid` or `ipc`. With `service:` it waits for that one.
  String? _mode(Node? node, String what, String name, Set<String> all, Map<String, Dependency> deps) {
    final mode = _text(node, what);
    if (mode == null || mode.isEmpty) return null;
    if (mode.startsWith('service:')) {
      final other = mode.substring(8);
      if (!all.contains(other) || other == name) _bad(node!, 'There is no other service "$other"');
      deps.putIfAbsent(other, () => const Dependency(restart: true));
      return mode;
    }
    final known = switch (what) {
      'network_mode' => const {'host', 'none', 'bridge'},
      'pid' => const {'host'},
      _ => const {'host', 'none', 'private', 'shareable'},
    };
    if (!known.contains(mode) && !mode.startsWith('container:')) _bad(node!, 'The app does not know this value of "$what"');
    return mode;
  }

  Map<String, Map<String, dynamic>> _attached(Node? node, String service, String containerName) {
    final wanted = <String, Node?>{};
    if (node?.value is List) {
      for (final n in _list(node, 'networks')) {
        wanted[_text(n, 'networks') ?? _bad(n, 'There is nothing here')] = n;
      }
    } else {
      wanted.addAll(_map(node, 'networks'));
    }
    if (wanted.isEmpty) wanted['default'] = null;
    final found = <(int, String, Map<String, dynamic>)>[];
    wanted.forEach((key, n) {
      if (_broken.contains('network $key')) throw _Bad();
      final network = _networks[key] ?? _bad(n!, 'The network "$key" is not in the list of networks at the end of the file');
      _usedNetworks.add(key);
      final m = n?.value is Map ? _map(n, key) : const <String, Node>{};
      _only(m, key, const {'aliases', 'ipv4_address', 'ipv6_address', 'mac_address', 'priority'});
      final v4 = _text(m['ipv4_address'], 'ipv4_address'), v6 = _text(m['ipv6_address'], 'ipv6_address');
      found.add((
        _int(m['priority'], 'priority') ?? 0,
        key,
        {
          'Name': network.name,
          'Aliases': {containerName, service, ..._texts(m['aliases'], 'aliases')}.toList(),
          if (v4 != null || v6 != null) 'IPAMConfig': {'IPv4Address': ?v4, 'IPv6Address': ?v6},
          'MacAddress': ?_text(m['mac_address'], 'mac_address'),
        }
      ));
    });
    found.sort((a, b) => a.$1 != b.$1 ? b.$1.compareTo(a.$1) : a.$2.compareTo(b.$2));
    return {for (final (_, _, endpoint) in found) endpoint['Name'] as String: {...endpoint}..remove('Name')};
  }
}
