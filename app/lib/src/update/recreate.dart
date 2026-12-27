/// What a container has to look like to take the place of another one with a
/// newer image. Works on Docker's own answers, so that settings this app does
/// not know are passed on.
library;

import 'dart:convert';

import 'package:collection/collection.dart';

import '../api/models/docker_container.dart';
import '../state/container_actions.dart';

/// On the new container: the id of the one it replaces, the name it is to
/// get, and whether the old one ran. With these any phone can tell what was
/// going on when an update was cut off.
const kReplacesLabel = 'dev.retransmit.docker-mobile.replaces';
const kNameLabel = 'dev.retransmit.docker-mobile.name';
const kWasRunningLabel = 'dev.retransmit.docker-mobile.was-running';

/// The restart policy the container is to have, as JSON. The new one gets it
/// only when it takes over, and the old one loses it for that time: else a
/// restart of the machine could start both, on the same data.
const kPolicyLabel = 'dev.retransmit.docker-mobile.restart-policy';

/// What [kPolicyLabel] says on [container], a create request or an inspect.
/// Null without it.
Map<String, dynamic>? policyIn(Map<String, dynamic> container) {
  final labels = (container['Labels'] ?? (container['Config'] as Map?)?['Labels']) as Map?;
  try {
    return switch (jsonDecode(labels?[kPolicyLabel] as String? ?? 'null')) { final Map<String, dynamic> p => p, _ => null };
  } on FormatException {
    return null;
  }
}

const _same = DeepCollectionEquality();

String shortId(String id) => id.length > 12 ? id.substring(0, 12) : id;

/// "/data/" and "/data" are one path.
String _path(String p) => p.length > 1 && p.endsWith('/') ? _path(p.substring(0, p.length - 1)) : p;

String nameOf(Map<String, dynamic> container) => (container['Name'] as String? ?? '').replaceFirst(RegExp('^/'), '');

/// The create request, and the networks to attach before the first start.
class NewContainer {
  final Map<String, dynamic> body;
  final Map<String, Map<String, dynamic>> connect;
  const NewContainer(this.body, this.connect);
}

/// Null when [container] can be updated, else the reason for the user.
String? whyNotUpdatable(Map<String, dynamic> container, List<DockerContainer> all) {
  final config = container['Config'] as Map? ?? const {};
  final host = container['HostConfig'] as Map? ?? const {};
  final id = container['Id'] as String;
  final labels = {for (final e in (config['Labels'] as Map? ?? const {}).entries) '${e.key}': '${e.value ?? ''}'};
  final image = config['Image'] as String? ?? '';
  if (looksLikeAgent(image, labels)) {
    return 'This looks like the agent the app is connected through. Updating it here would cut the connection half way. '
        'Run this on the server, in the folder of its Compose file:\n\ndocker compose pull && docker compose up -d';
  }
  if (labels.containsKey('com.docker.swarm.task.id') || labels.containsKey('com.docker.swarm.service.id')) {
    return 'Swarm runs this container and would start its own in its place.';
  }
  if (all.any((c) => c.id == labels[kReplacesLabel] || c.labels[kReplacesLabel] == id)) {
    return 'An earlier update of this container is not finished.';
  }
  if (isFixedImage(image, container['Image'] as String? ?? '')) {
    return 'Its image is fixed by digest or id, so there is no newer one of it.';
  }
  if ((container['State'] as Map?)?['Paused'] == true) return 'It is paused. Unpause or stop it first.';
  final linked = all.where((c) => c.id == id).expand((c) => c.linkedBy).toList();
  if (linked.isNotEmpty) {
    return '${linked.join(', ')} ${linked.length == 1 ? 'has' : 'have'} a link to this container and would lose it.';
  }
  if (host['AutoRemove'] == true) {
    return 'It removes itself when it stops, so there would be nothing to go back to.';
  }
  final users = [
    for (final c in all)
      if (c.id != id && (c.networkNames.contains('container:$id') || c.networkNames.contains('container:${nameOf(container)}')))
        c.name,
  ];
  if (users.isNotEmpty) {
    return '${users.join(', ')} ${users.length == 1 ? 'uses' : 'use'} the network of this container and would lose it.';
  }
  return null;
}

/// Whether [ref] names one certain image and not a name that moves on.
bool isFixedImage(String ref, String imageId) =>
    ref.isEmpty ||
    ref.contains('@') ||
    ref.startsWith('sha256:') ||
    (RegExp(r'^[0-9a-f]{12,64}$').hasMatch(ref) && imageId.startsWith('sha256:$ref'));

/// The request for a container with the settings of [container] on a newer
/// image. What [oldImage] brought is taken out, so that the values of the new
/// image count. [manyEndpoints]: the API is 1.44 or later.
///
/// [noMac] are the networks that do not take a MAC address.
NewContainer newContainerFor(Map<String, dynamic> container, Map<String, dynamic> oldImage,
    {required bool manyEndpoints, Set<String> noMac = const {}}) {
  final source = jsonDecode(jsonEncode(container)) as Map<String, dynamic>;
  final config = source['Config'] as Map<String, dynamic>;
  final host = source['HostConfig'] as Map<String, dynamic>;
  final image = oldImage['Config'] as Map<String, dynamic>? ?? const {};
  final id = source['Id'] as String;

  _dropImageValues(config, image);
  final labels = (config['Labels'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
  config['Labels'] = {
    ...labels,
    kReplacesLabel: id,
    kNameLabel: nameOf(source),
    kWasRunningLabel: '${(source['State'] as Map?)?['Running'] == true}',
    kPolicyLabel: jsonEncode(host['RestartPolicy'] ?? const {'Name': 'no', 'MaximumRetryCount': 0}),
  };
  host['RestartPolicy'] = {'Name': 'no', 'MaximumRetryCount': 0};

  final mode = host['NetworkMode'] as String? ?? '';
  final borrowed = mode.startsWith('container:');
  // A host name nobody chose, or one that Docker refuses beside these modes.
  if (config['Hostname'] == shortId(id) || borrowed || host['UTSMode'] == 'host') config.remove('Hostname');
  if (borrowed) config.remove('ExposedPorts');

  _nameVolumes(host, (source['Mounts'] as List? ?? const []).cast<Map<String, dynamic>>());
  // "/db:/web/alias" comes back, "db:alias" is taken.
  host['Links'] = [
    for (final link in (host['Links'] as List? ?? const []).cast<String>())
      '${link.split(':').first.replaceFirst('/', '')}:${link.split('/').last}',
  ];

  final connect = <String, Map<String, dynamic>>{};
  Map<String, dynamic>? networking;
  if (!borrowed && mode != 'host' && mode != 'none') {
    final attached = ((source['NetworkSettings'] as Map?)?['Networks'] as Map?)?.cast<String, dynamic>() ?? const {};
    if (attached.isNotEmpty) {
      final byMode = attached.entries.where((e) =>
          e.key == mode || (e.value as Map)['NetworkID'] == mode || e.key == 'bridge' && (mode == 'default' || mode == ''));
      final first = byMode.isEmpty ? attached.keys.first : byMode.first.key;
      if (byMode.isEmpty) host['NetworkMode'] = first;
      final all = {for (final e in attached.entries) e.key: _endpoint(e.value as Map, id, mac: !noMac.contains(e.key))};
      if (manyEndpoints) {
        networking = {'EndpointsConfig': all};
      } else {
        networking = {'EndpointsConfig': {first: all.remove(first)}};
        connect.addAll(all);
      }
    }
  }

  config.removeWhere((_, v) => v == null);
  host.removeWhere((_, v) => v == null);
  return NewContainer({...config, 'HostConfig': host, 'NetworkingConfig': ?networking}, connect);
}

void _dropImageValues(Map<String, dynamic> config, Map<String, dynamic> image) {
  bool like(String key) => _same.equals(config[key] ?? const [], image[key] ?? const []);
  List<dynamic> list(Map<String, dynamic> from, String key) => from[key] as List? ?? const [];
  if (like('Entrypoint')) {
    config.remove('Entrypoint');
    if (like('Cmd')) config.remove('Cmd');
  } else if (list(config, 'Entrypoint').isEmpty) {
    // It was taken away on purpose; this is how to say so.
    config['Entrypoint'] = [''];
  }
  final env = list(image, 'Env');
  config['Env'] = [for (final e in list(config, 'Env')) if (!env.contains(e)) e];
  for (final key in ['Labels', 'ExposedPorts', 'Volumes']) {
    final theirs = image[key] as Map? ?? const {};
    config[key] = {
      for (final MapEntry(key: name, :value) in (config[key] as Map? ?? const {}).entries)
        if (!theirs.containsKey(name) || !_same.equals(theirs[name], value)) name as String: value,
    };
  }
  for (final key in ['Healthcheck', 'WorkingDir', 'StopSignal', 'User', 'Shell', 'OnBuild', 'ArgsEscaped']) {
    if (_same.equals(config[key], image[key])) config.remove(key);
  }
}

/// Volumes without a name would come back empty: they are mounted by the
/// name Docker gave them.
void _nameVolumes(Map<String, dynamic> host, List<Map<String, dynamic>> mounts) {
  final names = {
    for (final m in mounts)
      if (m['Type'] == 'volume' && m['Name'] is String && m['Name'] != '') m['Destination'] as String: m,
  };
  final binds = (host['Binds'] as List? ?? const []).cast<String>();
  // host:container[:options]; a volume by name has no slash before the colon.
  final covered = {for (final b in binds) _path(b.split(':').elementAtOrNull(1) ?? b)};
  for (final m in (host['Mounts'] as List? ?? const []).cast<Map<String, dynamic>>()) {
    final target = _path(m['Target'] as String? ?? '');
    covered.add(target);
    if (m['Type'] == 'volume' && (m['Source'] as String? ?? '').isEmpty && names.containsKey(target)) {
      m['Source'] = names[target]!['Name'];
    }
  }
  host['Binds'] = [
    ...binds,
    for (final MapEntry(key: target, value: m) in names.entries)
      if (!covered.contains(target)) '${m['Name']}:$target${m['RW'] == false ? ':ro' : ''}',
  ];
}

/// What a person can have set of a network attachment.
Map<String, dynamic> _endpoint(Map<dynamic, dynamic> e, String id, {bool mac = true}) {
  final aliases = {
    for (final a in (e['Aliases'] as List? ?? const []).cast<String>())
      if (a != shortId(id)) a,
  };
  bool set(Object? v) => v is Map ? v.isNotEmpty : v is List ? v.isNotEmpty : v != null && v != 0 && v != '';
  // Docker does not say whether a person chose the address. One it made up
  // does no harm either, as the old container never runs beside the new one;
  // but older versions make it from the IP address, which can be another now.
  final address = e['MacAddress'] as String? ?? '';
  final parts = (e['IPAddress'] as String? ?? '').split('.').map(int.tryParse);
  final fromIp = ['02', '42', for (final p in parts) (p ?? 0).toRadixString(16).padLeft(2, '0')].join(':');
  return {
    for (final key in ['IPAMConfig', 'Links', 'DriverOpts', 'GwPriority'])
      if (set(e[key])) key: e[key],
    if (aliases.isNotEmpty) 'Aliases': aliases.toList(),
    if (mac && address.isNotEmpty && address != fromIp) 'MacAddress': address,
  };
}

/// What the container [after] lacks of [before], in words for the user. [sent]
/// is the request it was made with. Values are not shown: they can be secret.
List<String> differences({
  required Map<String, dynamic> before,
  required Map<String, dynamic> after,
  required Map<String, dynamic> sent,
  required Map<String, dynamic> newImage,
}) {
  final found = <String>[];
  Map<String, (Object?, Object?, bool)> mounts(Map<String, dynamic> c) => {
        for (final m in (c['Mounts'] as List? ?? const []).cast<Map>())
          m['Destination'] as String: (m['Type'], m['Type'] == 'volume' ? m['Name'] : m['Source'], m['RW'] != false),
      };
  final old = mounts(before), now = mounts(after);
  for (final MapEntry(key: target, value: mount) in old.entries) {
    if (now[target] != mount) found.add('${now.containsKey(target) ? 'Another mount' : 'No mount'} at $target');
  }
  final own = ((newImage['Config'] as Map?)?['Volumes'] as Map? ?? const {}).keys.map((k) => _path(k as String)).toSet();
  for (final target in now.keys) {
    if (!old.containsKey(target) && !own.contains(target)) found.add('An extra mount at $target');
  }

  final a = before['HostConfig'] as Map, b = after['HostConfig'] as Map;
  // Mounts are compared above and networks below, the restart policy is
  // given later; the rest is not a setting.
  const skip = {'RestartPolicy', 'Binds', 'Mounts', 'NetworkMode', 'Links', 'ContainerIDFile', 'MaskedPaths', 'ReadonlyPaths', 'ConsoleSize'};
  for (final key in {...a.keys, ...b.keys}) {
    if (!skip.contains(key) && !_same.equals(_bare(a[key]), _bare(b[key]))) found.add('Another $key');
  }

  final asked = sent['NetworkingConfig'] == null
      ? const <String, dynamic>{}
      : ((before['NetworkSettings'] as Map?)?['Networks'] as Map? ?? const {}).cast<String, dynamic>();
  final got = ((after['NetworkSettings'] as Map?)?['Networks'] as Map? ?? const {}).cast<String, dynamic>();
  final id = before['Id'] as String;
  for (final MapEntry(key: name, value: e) in asked.entries) {
    if (got[name] == null) {
      found.add('Not in the network $name');
      continue;
    }
    final want = _endpoint(e as Map, id), have = _endpoint(got[name] as Map, after['Id'] as String);
    final aliases = (have['Aliases'] as List? ?? const []).toSet();
    if (!_same.equals(want['IPAMConfig'], have['IPAMConfig']) ||
        !(want['Aliases'] as List? ?? const []).every(aliases.contains)) {
      found.add('Another address or alias in the network $name');
    }
  }

  final config = after['Config'] as Map;
  final env = (config['Env'] as List? ?? const []).toSet();
  for (final e in (sent['Env'] as List? ?? const []).cast<String>()) {
    if (!env.contains(e)) found.add('Another value of ${e.split('=').first}');
  }
  final labels = config['Labels'] as Map? ?? const {};
  for (final MapEntry(key: name, :value) in (sent['Labels'] as Map? ?? const {}).entries) {
    // These two are of the time when the update began.
    if (name == kWasRunningLabel || name == kPolicyLabel) continue;
    if (labels[name] != value) found.add('Another label $name');
  }
  for (final key in ['Cmd', 'User', 'WorkingDir', 'Hostname']) {
    if (sent.containsKey(key) && !_same.equals(_bare(sent[key]), _bare(config[key]))) found.add('Another $key');
  }
  return found;
}

/// Docker says "not set" in several ways: null, "", 0, false, [] and {}.
Object? _bare(Object? v) => switch (v) {
      '' || 0 || false => null,
      final List<dynamic> l => l.isEmpty ? null : [for (final e in l) _bare(e)],
      final Map<dynamic, dynamic> m => () {
          final kept = {
            for (final e in m.entries)
              if (_bare(e.value) != null) e.key: _bare(e.value),
          };
          return kept.isEmpty ? null : kept;
        }(),
      _ => v,
    };
