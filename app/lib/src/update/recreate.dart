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

const _same = DeepCollectionEquality();

String shortId(String id) => id.length > 12 ? id.substring(0, 12) : id;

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
NewContainer newContainerFor(Map<String, dynamic> container, Map<String, dynamic> oldImage, {required bool manyEndpoints}) {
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
  };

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
      final all = {for (final e in attached.entries) e.key: _endpoint(e.value as Map, id)};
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
  final covered = {for (final b in binds) b.split(':').elementAtOrNull(1) ?? b};
  for (final m in (host['Mounts'] as List? ?? const []).cast<Map<String, dynamic>>()) {
    final target = m['Target'] as String? ?? '';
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
Map<String, dynamic> _endpoint(Map<dynamic, dynamic> e, String id) {
  final aliases = {
    for (final a in (e['Aliases'] as List? ?? const []).cast<String>())
      if (a != shortId(id)) a,
  };
  bool set(Object? v) => v is Map ? v.isNotEmpty : v is List ? v.isNotEmpty : v != null && v != 0 && v != '';
  final mac = e['MacAddress'] as String? ?? '';
  // Docker makes up addresses with the "locally administered" bit. One
  // without it was chosen by a person.
  final first = int.tryParse(mac.split(':').first, radix: 16);
  return {
    for (final key in ['IPAMConfig', 'Links', 'DriverOpts', 'GwPriority'])
      if (set(e[key])) key: e[key],
    if (aliases.isNotEmpty) 'Aliases': aliases.toList(),
    if (first != null && first & 2 == 0) 'MacAddress': mac,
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
  final own = ((newImage['Config'] as Map?)?['Volumes'] as Map? ?? const {}).keys.toSet();
  for (final target in now.keys) {
    if (!old.containsKey(target) && !own.contains(target)) found.add('An extra mount at $target');
  }

  final a = before['HostConfig'] as Map, b = after['HostConfig'] as Map;
  // Mounts are compared above and networks below; the rest is not a setting.
  const skip = {'Binds', 'Mounts', 'NetworkMode', 'Links', 'ContainerIDFile', 'MaskedPaths', 'ReadonlyPaths', 'ConsoleSize'};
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
