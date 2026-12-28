class ContainerStateInfo {
  final String status;
  final bool running;
  final bool paused;
  final int? exitCode;
  final String? startedAt;
  const ContainerStateInfo({
    required this.status,
    required this.running,
    required this.paused,
    this.exitCode,
    this.startedAt,
  });

  factory ContainerStateInfo.fromJson(Map<String, dynamic> json) => ContainerStateInfo(
        status: json['Status'] as String? ?? '',
        running: json['Running'] as bool? ?? false,
        paused: json['Paused'] as bool? ?? false,
        exitCode: json['ExitCode'] as int?,
        startedAt: json['StartedAt'] as String?,
      );
}

class PortMapping {
  final String? ip;
  final int? privatePort;
  final int? publicPort;
  final String type;
  const PortMapping({this.ip, this.privatePort, this.publicPort, required this.type});
}

class MountInfo {
  /// `volume`, `bind`, `tmpfs` and others.
  final String type;
  final String source;
  final String destination;
  final String mode;
  final bool rw;
  const MountInfo({this.type = '', required this.source, required this.destination, required this.mode, required this.rw});

  factory MountInfo.fromJson(Map<String, dynamic> json) => MountInfo(
        type: json['Type'] as String? ?? '',
        source: json['Source'] as String? ?? '',
        destination: json['Destination'] as String? ?? '',
        mode: json['Mode'] as String? ?? '',
        rw: json['RW'] as bool? ?? false,
      );
}

/// A network a container is attached to.
class ContainerNetwork {
  final String id, name;

  /// Empty while the container is not running.
  final List<String> addresses;

  /// What others in the network can call it.
  final List<String> aliases;
  const ContainerNetwork({required this.id, required this.name, this.addresses = const [], this.aliases = const []});
}

/// What a container may use, and when Docker starts it again.
class ContainerLimits {
  /// In bytes; null without a limit. [memorySwap] is memory and swap together
  /// as Docker keeps it: 0 when never set, -1 without a limit.
  final int? memory;
  final int memorySwap;

  /// In billionths of a CPU; null without a limit.
  final int? nanoCpus;

  /// The CPUs were given as a share of a period in microseconds, which Docker does not mix
  /// with the other way. Null for the other way.
  final int? cpuPeriod;
  final int? pids;
  final String restart;
  final int retries;
  const ContainerLimits(
      {this.memory, this.memorySwap = 0, this.nanoCpus, this.cpuPeriod, this.pids, this.restart = 'no', this.retries = 0});

  factory ContainerLimits.fromJson(Map<String, dynamic> host) {
    int? above(String key) {
      final v = (host[key] as num?)?.toInt() ?? 0;
      return v > 0 ? v : null;
    }

    final policy = host['RestartPolicy'] as Map? ?? const {};
    final quota = above('CpuQuota'), nano = above('NanoCpus');
    final period = nano == null && quota != null ? above('CpuPeriod') ?? 100000 : null;
    final name = policy['Name'] as String? ?? '';
    return ContainerLimits(
      memory: above('Memory'),
      memorySwap: (host['MemorySwap'] as num?)?.toInt() ?? 0,
      nanoCpus: nano ?? (period == null ? null : (quota! / period * 1e9).round()),
      cpuPeriod: period,
      pids: above('PidsLimit'),
      restart: name.isEmpty ? 'no' : name,
      retries: (policy['MaximumRetryCount'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Rich view of `GET /containers/{id}/json` for the detail screen.
class ContainerDetail {
  final String id;
  final String name;
  final String image;
  final Map<String, String> labels;
  final String command;
  final String created;
  final ContainerStateInfo state;
  final List<PortMapping> ports;
  final List<MountInfo> mounts;
  final List<String> env;
  final String restartPolicy;
  final List<String> networks;
  final List<ContainerNetwork> attached;

  /// `bridge`, `host`, `none`, a network or `container:ID`.
  final String networkMode;
  final ContainerLimits limits;
  final String workingDir;

  const ContainerDetail({
    required this.id,
    required this.name,
    required this.image,
    this.labels = const {},
    required this.command,
    required this.created,
    required this.state,
    required this.ports,
    required this.mounts,
    required this.env,
    required this.restartPolicy,
    required this.networks,
    this.attached = const [],
    this.networkMode = '',
    this.limits = const ContainerLimits(),
    this.workingDir = '',
  });

  /// The Compose project it belongs to.
  String? get stack {
    final project = labels['com.docker.compose.project']?.trim() ?? '';
    return project.isEmpty ? null : project;
  }

  factory ContainerDetail.fromJson(Map<String, dynamic> json) {
    final config = (json['Config'] as Map<String, dynamic>?) ?? const {};
    final stateObj = (json['State'] as Map<String, dynamic>?) ?? const {};
    final hostConfig = (json['HostConfig'] as Map<String, dynamic>?) ?? const {};
    final netSettings = (json['NetworkSettings'] as Map<String, dynamic>?) ?? const {};
    final rawName = json['Name'] as String? ?? '';
    final cmd = (config['Cmd'] as List?)?.cast<String>() ?? const <String>[];
    return ContainerDetail(
      id: json['Id'] as String? ?? '',
      name: rawName.startsWith('/') ? rawName.substring(1) : rawName,
      image: config['Image'] as String? ?? '',
      labels: (config['Labels'] as Map?)?.map((k, v) => MapEntry('$k', '${v ?? ''}')) ?? const {},
      command: cmd.join(' '),
      created: json['Created'] as String? ?? '',
      state: ContainerStateInfo.fromJson(stateObj),
      ports: _parsePorts(netSettings['Ports'] as Map<String, dynamic>?),
      mounts: ((json['Mounts'] as List?) ?? const [])
          .map((m) => MountInfo.fromJson(m as Map<String, dynamic>))
          .followedBy([
            // Those given with --tmpfs are not among the mounts.
            for (final at in ((hostConfig['Tmpfs'] as Map?) ?? const {}).keys)
              MountInfo(type: 'tmpfs', source: 'tmpfs', destination: '$at', mode: '', rw: true),
          ])
          .toList(),
      env: (config['Env'] as List?)?.cast<String>() ?? const [],
      restartPolicy: (hostConfig['RestartPolicy'] as Map<String, dynamic>?)?['Name'] as String? ?? '',
      networks: (netSettings['Networks'] as Map<String, dynamic>?)?.keys.toList() ?? const [],
      attached: [
        for (final MapEntry(:key, :value) in ((netSettings['Networks'] as Map?) ?? const {}).entries)
          if (value is Map)
            ContainerNetwork(
              id: value['NetworkID'] as String? ?? '',
              name: '$key',
              addresses: [
                for (final a in [value['IPAddress'], value['GlobalIPv6Address']])
                  if (a is String && a.isNotEmpty) a,
              ],
              // Docker lists the short id and the name among them.
              aliases: {...?(value['Aliases'] as List?)?.cast<String>(), ...?(value['DNSNames'] as List?)?.cast<String>()}
                  .where((a) => a != rawName.replaceFirst('/', '') && !(json['Id'] as String? ?? '').startsWith(a))
                  .toList(),
            ),
      ],
      networkMode: hostConfig['NetworkMode'] as String? ?? '',
      limits: ContainerLimits.fromJson(hostConfig),
      workingDir: config['WorkingDir'] as String? ?? '',
    );
  }

  static List<PortMapping> _parsePorts(Map<String, dynamic>? ports) {
    if (ports == null) return const [];
    final result = <PortMapping>[];
    ports.forEach((key, value) {
      final parts = key.split('/');
      final priv = int.tryParse(parts.first);
      final type = parts.length > 1 ? parts[1] : 'tcp';
      final bindings = value as List?;
      if (bindings == null || bindings.isEmpty) {
        result.add(PortMapping(privatePort: priv, type: type));
      } else {
        for (final b in bindings) {
          final bm = b as Map<String, dynamic>;
          result.add(PortMapping(
            ip: bm['HostIp'] as String?,
            privatePort: priv,
            publicPort: int.tryParse(bm['HostPort'] as String? ?? ''),
            type: type,
          ));
        }
      }
    });
    return result;
  }
}
