import '../api/models/container_detail.dart' show PortMapping;
import '../api/models/docker_container.dart';

/// What the chips above the container list choose from.
enum ContainerFilter { all, running, stopped, problems, updates }

/// Up in some form. Everything else, also a state Docker adds later, counts
/// as stopped.
bool isRunning(DockerContainer c) => const {'running', 'paused', 'restarting'}.contains(c.state);

/// Something went wrong that nobody asked for. 137 and 143 are how a
/// container ends that was stopped, so they are not a problem.
bool isProblem(DockerContainer c) =>
    c.state == 'restarting' ||
    c.state == 'dead' ||
    (c.state == 'exited' && !const {null, 0, 137, 143}.contains(c.exitCode)) ||
    (isRunning(c) && c.health == ContainerHealth.unhealthy);

/// The published ports, `outside:inside`: at most three, then how many more.
String portText(List<PortMapping> ports) {
  final published = ports.where((p) => p.publicPort != null).toList()
    ..sort((a, b) => a.publicPort!.compareTo(b.publicPort!));
  // Docker lists IPv4 and IPv6 as two mappings.
  final texts = {
    for (final p in published) '${p.publicPort}:${p.privatePort}${p.type == 'tcp' ? '' : '/${p.type}'}',
  };
  final more = texts.length - 3;
  return texts.take(3).join(', ') + (more > 0 ? ' +$more' : '');
}

/// One line of the container list.
sealed class ContainerEntry {}

class AttentionHeader extends ContainerEntry {
  final int count;
  AttentionHeader(this.count);
}

/// The numbers are of the whole stack, whatever is filtered.
class StackHeader extends ContainerEntry {
  final String name;
  final int running, total, problems;
  final bool folded;
  StackHeader(this.name, {required this.running, required this.total, required this.problems, required this.folded});
}

class ContainerItem extends ContainerEntry {
  final DockerContainer container;
  final bool inStack;
  ContainerItem(this.container, {this.inStack = false});
}

class ContainerView {
  final List<ContainerEntry> entries;

  /// How many each chip would show with the present search.
  final Map<ContainerFilter, int> counts;
  const ContainerView(this.entries, this.counts);
}

bool _passes(DockerContainer c, ContainerFilter filter, Set<String> updates) => switch (filter) {
      ContainerFilter.all => true,
      ContainerFilter.running => isRunning(c),
      ContainerFilter.stopped => !isRunning(c),
      ContainerFilter.problems => isProblem(c),
      ContainerFilter.updates => updates.contains(c.id),
    };

int _byName(DockerContainer a, DockerContainer b) {
  final names = a.name.toLowerCase().compareTo(b.name.toLowerCase());
  return names != 0 ? names : a.id.compareTo(b.id);
}

/// Puts what needs attention first, then everything else by name, with the
/// containers of a Compose stack together when there are two or more.
/// [updates] are the ids of those there is a newer image for.
ContainerView buildContainerView(List<DockerContainer> all,
    {String search = '', ContainerFilter filter = ContainerFilter.all, Set<String> folded = const {}, Set<String> updates = const {}}) {
  final stacks = <String, List<DockerContainer>>{};
  for (final c in all) {
    if (c.stack case final stack?) (stacks[stack] ??= []).add(c);
  }
  stacks.removeWhere((_, members) => members.length < 2);

  final needle = search.trim().toLowerCase();
  final found = needle.isEmpty
      ? all
      : all
          .where((c) => [c.name, c.image, c.stack ?? ''].any((text) => text.toLowerCase().contains(needle)))
          .toList();
  final narrowed = needle.isNotEmpty || filter != ContainerFilter.all;
  final visible = found.where((c) => _passes(c, filter, updates)).toList()..sort(_byName);

  final attention = visible.where(isProblem).toList();
  final members = <String, List<DockerContainer>>{};
  // What is placed by name: single containers, and stacks.
  final places = <(String, List<ContainerEntry>)>[];
  for (final c in visible) {
    if (isProblem(c)) continue;
    if (stacks.containsKey(c.stack)) {
      (members[c.stack!] ??= []).add(c);
    } else {
      places.add((c.name.toLowerCase(), [ContainerItem(c)]));
    }
  }
  for (final MapEntry(key: name, value: whole) in stacks.entries) {
    final shown = members[name] ?? const [];
    if (narrowed && shown.isEmpty) continue;
    final isFolded = !narrowed && folded.contains(name);
    places.add((
      name.toLowerCase(),
      [
        StackHeader(name,
            running: whole.where(isRunning).length,
            total: whole.length,
            problems: whole.where(isProblem).length,
            folded: isFolded),
        if (!isFolded)
          for (final c in shown) ContainerItem(c, inStack: true),
      ],
    ));
  }
  // The sort is not stable, so equal names fall back to their first position.
  final order = [for (var i = 0; i < places.length; i++) i]
    ..sort((a, b) {
      final names = places[a].$1.compareTo(places[b].$1);
      return names != 0 ? names : a.compareTo(b);
    });

  return ContainerView(
    [
      if (attention.isNotEmpty) AttentionHeader(attention.length),
      for (final c in attention) ContainerItem(c),
      for (final i in order) ...places[i].$2,
    ],
    {for (final f in ContainerFilter.values) f: found.where((c) => _passes(c, f, updates)).length},
  );
}
