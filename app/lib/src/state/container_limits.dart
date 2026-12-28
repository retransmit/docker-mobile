import '../api/models/container_detail.dart';
import 'providers.dart' show ServerSize;

const kLeastMemory = 6 * 1024 * 1024;
const kRestartPolicies = ['no', 'on-failure', 'unless-stopped', 'always'];

/// Why Docker would not take what is changed from [from] to [to], or null.
String? whyNotLimits(ContainerLimits from, ContainerLimits to, ServerSize server) {
  final memory = to.memory == from.memory ? null : to.memory;
  final cpus = to.nanoCpus == from.nanoCpus ? null : to.nanoCpus;
  final pids = to.pids == from.pids ? null : to.pids;
  if (memory != null && memory < kLeastMemory) return 'Docker wants at least 6 MB of memory.';
  if (cpus != null && cpus < 10000000) return 'Docker wants at least 0.01 CPUs.';
  if (cpus != null && server.cpus > 0 && cpus > server.cpus * 1000000000) return 'The server has ${server.cpus} CPUs.';
  if (pids != null && pids < 1) return 'At least one process.';
  return null;
}

/// The request that takes a container from [from] to [to]; empty when they
/// are the same. Docker takes 0 for "as it is": it cannot take a limit of
/// memory or CPUs away, so no limit becomes all that the server has.
Map<String, dynamic> updateFor({required ContainerLimits from, required ContainerLimits to, required ServerSize server}) {
  final body = <String, dynamic>{};
  if (to.memory != from.memory) {
    final memory = to.memory ?? server.memory;
    body['Memory'] = memory;
    final before = from.memory;
    // Docker wants to be told about swap with it. As `docker run` does, as
    // much again; otherwise what there was on top before.
    body['MemorySwap'] = from.memorySwap == -1
        ? -1
        : before == null || from.memorySwap < before
            ? memory * 2
            : memory + (from.memorySwap - before);
  }
  if (to.nanoCpus != from.nanoCpus) {
    final nano = to.nanoCpus ?? server.cpus * 1000000000;
    if (from.cpuPeriod case final period?) {
      body['CpuPeriod'] = period;
      body['CpuQuota'] = (nano / 1e9 * period).round();
    } else {
      body['NanoCpus'] = nano;
    }
  }
  if (to.pids != from.pids) body['PidsLimit'] = to.pids ?? -1;
  if (to.restart != from.restart || (to.restart == 'on-failure' && to.retries != from.retries)) {
    body['RestartPolicy'] = {'Name': to.restart, 'MaximumRetryCount': to.restart == 'on-failure' ? to.retries : 0};
  }
  return body;
}

/// What the user should agree to before [body] is sent.
List<String> limitWarnings({
  required ContainerLimits from,
  required Map<String, dynamic> body,
  required int? memoryNow,
  required bool isAgent,
}) {
  final memory = body['Memory'] as int?;
  return [
    if (memory != null && memoryNow != null && memory < memoryNow)
      'It uses more memory than that now. Docker may refuse, or the container may be killed.',
    if (memory != null && from.memory == null || (body['NanoCpus'] != null || body['CpuQuota'] != null) && from.nanoCpus == null)
      'Docker cannot take a limit of memory or CPUs away again. It can only be raised to all that the server has.',
    if (isAgent && ['Memory', 'NanoCpus', 'CpuQuota', 'PidsLimit'].any(body.containsKey))
      'This looks like the agent the app is connected through. With too little it stops working, and so does this app.',
    if (isAgent && (body['RestartPolicy'] as Map?)?['Name'] == 'no')
      'This looks like the agent the app is connected through. After a reboot it would not come back by itself.',
  ];
}
