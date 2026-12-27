import 'package:docker_mobile/src/api/models/container_detail.dart';
import 'package:docker_mobile/src/api/models/docker_container.dart';
import 'package:docker_mobile/src/state/container_view.dart';
import 'package:flutter_test/flutter_test.dart';

DockerContainer c(String name,
        {String state = 'running', String? status, String image = 'img', String stack = '', ContainerHealth health = ContainerHealth.none}) =>
    DockerContainer(
      id: 'id-$name',
      names: name.isEmpty ? const [] : ['/$name'],
      image: image,
      state: state,
      status: status ?? (state == 'exited' ? 'Exited (0) 1 day ago' : 'Up 1 day'),
      labels: {'com.docker.compose.project': stack},
      health: health,
    );

DockerContainer crashed(String name, {String stack = ''}) => c(name, state: 'exited', status: 'Exited (1) 1 day ago', stack: stack);

/// The entries in a form that is easy to read in a failure.
List<String> shown(ContainerView v) => [
      for (final e in v.entries)
        switch (e) {
          AttentionHeader() => '!${e.count}',
          StackHeader() => '[${e.name} ${e.running}/${e.total} ${e.problems}${e.folded ? ' folded' : ''}]',
          ContainerItem() => '${e.inStack ? '- ' : ''}${e.container.name}',
        },
    ];

final media = [
  c('sonarr', stack: 'lennox', image: 'linuxserver/sonarr'),
  c('Radarr', stack: 'lennox', image: 'linuxserver/radarr'),
  c('emby', stack: 'lennox', image: 'emby/embyserver'),
];

void main() {
  test('what a problem is', () {
    expect(isProblem(c('a', health: ContainerHealth.unhealthy)), isTrue);
    expect(isProblem(c('a', state: 'restarting')), isTrue);
    expect(isProblem(c('a', state: 'dead')), isTrue);
    expect(isProblem(crashed('a')), isTrue);
    for (final code in [0, 137, 143]) {
      expect(isProblem(c('a', state: 'exited', status: 'Exited ($code) 1 day ago')), isFalse, reason: '$code');
    }
    expect(isProblem(c('a', state: 'created', status: 'Created')), isFalse);
    expect(isProblem(c('a', state: 'paused')), isFalse);
    expect(isProblem(c('a', health: ContainerHealth.starting)), isFalse);
  });

  test('a stopped container keeps its last health, which is no problem then', () {
    expect(isProblem(c('a', state: 'exited', health: ContainerHealth.unhealthy)), isFalse);
  });

  group('portText', () {
    PortMapping p(int? pub, int priv, [String type = 'tcp', String ip = '0.0.0.0']) =>
        PortMapping(ip: ip, publicPort: pub, privatePort: priv, type: type);

    test('names a pair once for IPv4 and IPv6', () {
      expect(portText([p(8097, 8096), p(8097, 8096, 'tcp', '::')]), '8097:8096');
    });
    test('says udp, and leaves out what is not published', () {
      expect(portText([p(51413, 51413, 'udp'), p(null, 80)]), '51413:51413/udp');
      expect(portText([p(null, 80)]), '');
    });
    test('shows three and counts the rest', () {
      expect(portText([p(5, 5), p(1, 1), p(4, 4), p(2, 2), p(3, 3)]), '1:1, 2:2, 3:3 +2');
    });
  });

  test('by name, a stack at the place of its name, its members by name', () {
    final v = buildContainerView([c('zigbee'), ...media, c('Adguard'), c('mqtt')]);
    expect(shown(v), ['Adguard', '[lennox 3/3 0]', '- emby', '- Radarr', '- sonarr', 'mqtt', 'zigbee']);
  });

  test('what needs attention is at the top and nowhere else', () {
    final v = buildContainerView([c('a'), ...media, c('prowlarr', stack: 'lennox'), crashed('qbit', stack: 'lennox'), crashed('b')]);
    expect(shown(v),
        ['!2', 'b', 'qbit', 'a', '[lennox 4/5 1]', '- emby', '- prowlarr', '- Radarr', '- sonarr']);
  });

  test('a stack of one container has no header', () {
    expect(shown(buildContainerView([c('home', stack: 'home'), c('a', stack: 'x')])), ['a', 'home']);
  });

  test('a filter leaves the header, with the numbers of the whole stack', () {
    final all = [c('one', stack: 's'), c('two', stack: 's', state: 'exited')];
    expect(shown(buildContainerView(all, filter: ContainerFilter.running)), ['[s 1/2 0]', '- one']);
    expect(shown(buildContainerView(all, filter: ContainerFilter.stopped)), ['[s 1/2 0]', '- two']);
  });

  test('folding hides the members, but not while searching or filtering', () {
    expect(shown(buildContainerView(media, folded: {'lennox'})), ['[lennox 3/3 0 folded]']);
    expect(shown(buildContainerView(media, folded: {'lennox'}, search: 'son')), ['[lennox 3/3 0]', '- sonarr']);
    expect(shown(buildContainerView(media, folded: {'lennox'}, filter: ContainerFilter.running)),
        ['[lennox 3/3 0]', '- emby', '- Radarr', '- sonarr']);
  });

  test('the search looks at name, image and stack, and headers without a match go', () {
    final all = [...media, c('web', stack: 'x'), c('db', stack: 'x')];
    expect(shown(buildContainerView(all, search: ' SONARR ')), ['[lennox 3/3 0]', '- sonarr']);
    expect(shown(buildContainerView(all, search: 'linuxserver')), ['[lennox 3/3 0]', '- Radarr', '- sonarr']);
    expect(shown(buildContainerView(all, search: 'lennox')), ['[lennox 3/3 0]', '- emby', '- Radarr', '- sonarr']);
  });

  test('a stack whose only matches need attention has no empty header while filtering', () {
    final v = buildContainerView([...media, crashed('qbit', stack: 'lennox')], filter: ContainerFilter.problems);
    expect(shown(v), ['!1', 'qbit']);
  });

  test('the counts are of what the search leaves, whatever the chip', () {
    final all = [c('web1'), c('web2', state: 'paused'), crashed('web3'), c('web4', state: 'restarting'), c('db')];
    final v = buildContainerView(all, search: 'web', filter: ContainerFilter.stopped);
    expect(v.counts, {
      ContainerFilter.all: 4,
      ContainerFilter.running: 3,
      ContainerFilter.stopped: 1,
      ContainerFilter.problems: 2,
      ContainerFilter.updates: 0,
    });
    expect(shown(v), ['!1', 'web3']);
  });

  test('nothing at all, and containers without a name or with a blank stack', () {
    expect(buildContainerView(const []).entries, isEmpty);
    expect(shown(buildContainerView([c('', stack: ' '), c('', stack: ' ')])), ['id-', 'id-']);
  });
}
