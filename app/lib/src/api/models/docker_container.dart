import 'container_detail.dart' show PortMapping;

/// What a container's health check says.
enum ContainerHealth { none, starting, healthy, unhealthy }

/// A Docker container as returned by `GET /containers/json`.
///
/// Named `DockerContainer` (not `Container`) to avoid colliding with Flutter's
/// ubiquitous `Container` widget in any file that imports both.
class DockerContainer {
  final String id;
  final List<String> names;
  final String image;
  final String imageId;
  final String state;
  final String status;
  final Map<String, String> labels;
  final List<PortMapping> ports;

  /// Named and anonymous volumes; folders of the host are not in here.
  final Set<String> volumeNames;
  final Set<String> networkIds;

  /// The networks it is attached to, and the one its settings name: Docker
  /// needs that one again when the container starts.
  final Set<String> networkNames;
  final ContainerHealth health;

  const DockerContainer({
    required this.id,
    required this.names,
    required this.image,
    required this.state,
    required this.status,
    this.imageId = '',
    this.labels = const {},
    this.ports = const [],
    this.volumeNames = const {},
    this.networkIds = const {},
    this.networkNames = const {},
    this.health = ContainerHealth.none,
  });

  factory DockerContainer.fromJson(Map<String, dynamic> json) {
    final status = json['Status'] as String? ?? '';
    final networks = (json['NetworkSettings'] as Map?)?['Networks'] as Map? ?? const {};
    final mode = (json['HostConfig'] as Map?)?['NetworkMode'] as String? ?? '';
    return DockerContainer(
      id: json['Id'] as String,
      names: (json['Names'] as List?)?.cast<String>() ?? const [],
      image: json['Image'] as String? ?? '',
      imageId: json['ImageID'] as String? ?? '',
      state: json['State'] as String? ?? '',
      status: status,
      labels: (json['Labels'] as Map?)?.map((k, v) => MapEntry('$k', '${v ?? ''}')) ?? const {},
      ports: [
        for (final p in (json['Ports'] as List? ?? const []).cast<Map>())
          PortMapping(
            ip: p['IP'] as String?,
            privatePort: p['PrivatePort'] as int?,
            publicPort: p['PublicPort'] as int?,
            type: p['Type'] as String? ?? 'tcp',
          ),
      ],
      volumeNames: {
        for (final m in (json['Mounts'] as List? ?? const []).cast<Map>())
          if (m['Type'] == 'volume' && m['Name'] is String) m['Name'] as String,
      },
      networkIds: {
        for (final n in networks.values)
          if (n is Map && n['NetworkID'] is String && n['NetworkID'] != '') n['NetworkID'] as String,
      },
      networkNames: {...networks.keys.cast<String>(), if (mode.isNotEmpty) mode},
      health: _health((json['Health'] as Map?)?['Status'] as String?, status),
    );
  }

  /// Older daemons only say it inside the status text.
  static ContainerHealth _health(String? field, String status) => switch (field) {
        'healthy' => ContainerHealth.healthy,
        'unhealthy' => ContainerHealth.unhealthy,
        'starting' => ContainerHealth.starting,
        'none' => ContainerHealth.none,
        _ when status.contains('(healthy)') => ContainerHealth.healthy,
        _ when status.contains('(unhealthy)') => ContainerHealth.unhealthy,
        _ when status.contains('(health: starting)') => ContainerHealth.starting,
        _ => ContainerHealth.none,
      };

  /// The API puts a slash before every name; `docker ps` leaves it out. A
  /// name with another slash, "/app/db", is what a link from `app` calls it.
  String get name {
    final own = names.where((n) => n.lastIndexOf('/') <= 0).firstOrNull ?? '';
    final first = own.replaceFirst(RegExp('^/'), '');
    if (first.isNotEmpty) return first;
    return id.length > 12 ? id.substring(0, 12) : id;
  }

  /// The containers that reach this one through a link.
  Set<String> get linkedBy => {
        for (final n in names)
          if (n.lastIndexOf('/') > 0) n.split('/')[1],
      };

  /// The code it ended with, or null while it runs.
  int? get exitCode {
    final m = RegExp(r'^Exited \((\d+)\)').firstMatch(status);
    return m == null ? null : int.parse(m[1]!);
  }

  /// The Compose project, which is the folder's name unless set otherwise.
  String? get stack {
    final project = labels['com.docker.compose.project']?.trim() ?? '';
    return project.isEmpty ? null : project;
  }
}
