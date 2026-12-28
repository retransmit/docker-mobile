import 'package:docker_mobile/src/api/models/container_detail.dart';
import 'package:docker_mobile/src/api/models/docker_network.dart';
import 'package:docker_mobile/src/state/container_limits.dart';
import 'package:docker_mobile/src/state/container_networks.dart';
import 'package:docker_mobile/src/state/providers.dart' show ServerSize;
import 'package:flutter_test/flutter_test.dart';

const _mb = 1024 * 1024;
const ServerSize _server = (memory: 8000 * _mb, cpus: 8);

ContainerDetail _detail(Map<String, dynamic> host, [Map<String, dynamic> networks = const {}]) => ContainerDetail.fromJson({
      'Id': 'abcdef0123456789',
      'Name': '/web',
      'HostConfig': host,
      'NetworkSettings': {'Networks': networks},
    });

void main() {
  group('networks', () {
    test('shows addresses, and names other than its own', () {
      final c = _detail({'NetworkMode': 'shop'}, {
        'shop': {'NetworkID': 'n1', 'IPAddress': '10.0.0.5', 'GlobalIPv6Address': 'fd::5', 'Aliases': ['web', 'www'], 'DNSNames': ['web', 'www', 'abcdef012345']},
        'back': {'NetworkID': 'n2', 'IPAddress': '', 'Aliases': null},
      });
      expect(c.attached.map((n) => (n.id, n.name, n.addresses.join(), n.aliases.join())),
          [('n1', 'shop', '10.0.0.5fd::5', 'www'), ('n2', 'back', '', '')]);
    });

    test('says why they cannot be changed', () {
      for (final (mode, why) in const [('host', 'directly'), ('none', 'without a network'), ('container:x', 'another one')]) {
        expect(whyNotNetworks(_detail({'NetworkMode': mode})), contains(why));
      }
      expect(whyNotNetworks(_detail({'NetworkMode': 'bridge'})), isNull);
      expect(whyNotNetworks(_detail({'NetworkMode': 'shop'})), isNull);
    });

    test('offers only what can be joined', () {
      DockerNetwork n(String name, {String driver = 'bridge', String scope = 'local', bool attachable = false}) =>
          DockerNetwork(id: 'id-$name', name: name, driver: driver, scope: scope, attachable: attachable);
      final c = _detail({'NetworkMode': 'shop'}, {'shop': {'NetworkID': 'id-shop'}});
      expect(
          joinable([
            n('shop'), n('zoo'), n('bridge'), n('host', driver: 'host'), n('none', driver: 'null'), //
            n('ingress', driver: 'overlay', scope: 'swarm'), n('closed', driver: 'overlay', scope: 'swarm'),
            n('Open', driver: 'overlay', scope: 'swarm', attachable: true),
          ], c).map((n) => n.name),
          ['bridge', 'Open', 'zoo']);
    });

    test('the endpoint has only what was filled in', () {
      expect(endpointFor(), isEmpty);
      expect(endpointFor(alias: ' db ', address: '10.0.0.9'), {'Aliases': ['db'], 'IPAMConfig': {'IPv4Address': '10.0.0.9'}});
      expect(endpointFor(address: 'fd::9'), {'IPAMConfig': {'IPv6Address': 'fd::9'}});
    });
  });

  group('limits', () {
    ContainerLimits read(Map<String, dynamic> host) => ContainerLimits.fromJson(host);
    Map<String, dynamic> change(ContainerLimits from, ContainerLimits to) => updateFor(from: from, to: to, server: _server);

    test('reads what Docker says, and 0 as no limit', () {
      final none = read({'Memory': 0, 'MemorySwap': 0, 'NanoCpus': 0, 'PidsLimit': null, 'RestartPolicy': {'Name': '', 'MaximumRetryCount': 0}});
      expect((none.memory, none.nanoCpus, none.pids, none.restart), (null, null, null, 'no'));
      expect(read({'PidsLimit': -1}).pids, isNull);
      final quota = read({'CpuQuota': 50000, 'CpuPeriod': 100000});
      expect((quota.nanoCpus, quota.cpuPeriod), (500000000, 100000));
      expect(read({'CpuQuota': 50000}).nanoCpus, 500000000);
      expect(read({'RestartPolicy': {'Name': 'on-failure', 'MaximumRetryCount': 3}}).retries, 3);
    });

    test('nothing changed, nothing sent', () {
      const l = ContainerLimits(memory: 64 * _mb, memorySwap: 128 * _mb, nanoCpus: 1, pids: 5, restart: 'always');
      expect(change(l, l), isEmpty);
    });

    test('swap goes along with memory', () {
      const to = ContainerLimits(memory: 100 * _mb);
      expect(change(const ContainerLimits(), to), {'Memory': 100 * _mb, 'MemorySwap': 200 * _mb});
      expect(change(const ContainerLimits(memory: 64 * _mb, memorySwap: 128 * _mb), to), {'Memory': 100 * _mb, 'MemorySwap': 164 * _mb});
      expect(change(const ContainerLimits(memory: 64 * _mb, memorySwap: 64 * _mb), to), {'Memory': 100 * _mb, 'MemorySwap': 100 * _mb});
      expect(change(const ContainerLimits(memory: 64 * _mb, memorySwap: -1), to), {'Memory': 100 * _mb, 'MemorySwap': -1});
      expect(change(const ContainerLimits(memory: 64 * _mb), to), {'Memory': 100 * _mb, 'MemorySwap': 200 * _mb});
    });

    test('no limit becomes all that the server has', () {
      expect(change(const ContainerLimits(memory: 64 * _mb, memorySwap: 128 * _mb, nanoCpus: 500000000, pids: 5), const ContainerLimits()),
          {'Memory': 8000 * _mb, 'MemorySwap': 8064 * _mb, 'NanoCpus': 8000000000, 'PidsLimit': -1});
    });

    test('CPUs go the way the container has them', () {
      expect(change(const ContainerLimits(nanoCpus: 500000000, cpuPeriod: 50000), const ContainerLimits(nanoCpus: 1500000000)),
          {'CpuPeriod': 50000, 'CpuQuota': 75000});
      expect(change(const ContainerLimits(), const ContainerLimits(nanoCpus: 1500000000)), {'NanoCpus': 1500000000});
    });

    test('the restart policy', () {
      expect(change(const ContainerLimits(), const ContainerLimits(restart: 'on-failure', retries: 3)),
          {'RestartPolicy': {'Name': 'on-failure', 'MaximumRetryCount': 3}});
      expect(change(const ContainerLimits(restart: 'always', retries: 0), const ContainerLimits(restart: 'no', retries: 9)),
          {'RestartPolicy': {'Name': 'no', 'MaximumRetryCount': 0}});
    });

    test('what Docker would refuse is told before', () {
      expect(whyNotLimits(const ContainerLimits(), const ContainerLimits(memory: 5 * _mb), _server), contains('6 MB'));
      expect(whyNotLimits(const ContainerLimits(), const ContainerLimits(nanoCpus: 9000000000), _server), contains('8 CPUs'));
      expect(whyNotLimits(const ContainerLimits(), const ContainerLimits(nanoCpus: 1), _server), contains('0.01'));
      expect(whyNotLimits(const ContainerLimits(), const ContainerLimits(pids: 0), _server), isNotNull);
      expect(whyNotLimits(const ContainerLimits(), const ContainerLimits(memory: 6 * _mb, nanoCpus: 8000000000, pids: 1), _server), isNull);
    });

    test('what is not changed is not checked', () {
      const from = ContainerLimits(nanoCpus: 99000000000, cpuPeriod: 100000);
      expect(whyNotLimits(from, const ContainerLimits(nanoCpus: 99000000000, memory: 64 * _mb), _server), isNull);
    });

    test('warns before what cannot be taken back or can stop something', () {
      List<String> warn(Map<String, dynamic> body, {ContainerLimits from = const ContainerLimits(), int? now, bool agent = false}) =>
          limitWarnings(from: from, body: body, memoryNow: now, isAgent: agent);
      expect(warn({'Memory': 10}).single, contains('cannot take a limit'));
      expect(warn({'NanoCpus': 10}).single, contains('cannot take a limit'));
      expect(warn({'Memory': 10}, from: const ContainerLimits(memory: 5)), isEmpty);
      expect(warn({'Memory': 10}, from: const ContainerLimits(memory: 50), now: 20).single, contains('killed'));
      expect(warn({'PidsLimit': 10}), isEmpty);
      expect(warn({'PidsLimit': 10}, agent: true).single, contains('agent'));
      expect(warn({'CpuPeriod': 1, 'CpuQuota': 10}, from: const ContainerLimits(nanoCpus: 1), agent: true).single, contains('agent'));
      expect(warn({'RestartPolicy': {'Name': 'no'}}, agent: true).single, contains('reboot'));
    });
  });
}
