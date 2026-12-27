import '../api/models/docker_container.dart';
import '../state/container_view.dart';
import 'recreate.dart';
import 'update_steps.dart';

/// An update that left something to do.
class UnfinishedUpdate {
  final String oldId, name;

  /// The new container is there, so it can be finished.
  final bool canFinish;

  /// Finishing is the likely wish: the new one is under way or running.
  final bool forward;
  const UnfinishedUpdate({required this.oldId, required this.name, required this.canFinish, required this.forward});
}

/// Seen from the container list alone, so by any phone and after a crash.
List<UnfinishedUpdate> unfinishedUpdates(List<DockerContainer> all) {
  final byId = {for (final c in all) c.id: c};
  final names = {for (final c in all) c.name};
  final replaced = {for (final c in all) ?c.labels[kReplacesLabel]};
  return [
    for (final c in all)
      if (byId[c.labels[kReplacesLabel]] case final old?) ...[
        if (c.labels[kNameLabel] case final name?)
          UnfinishedUpdate(
            oldId: old.id,
            name: name,
            canFinish: true,
            // With the old one running under its name nothing has begun.
            forward: isRunning(c) || old.name == retiredName(name, old.id),
          ),
      ] else if (!replaced.contains(c.id) && c.name.endsWith(retiredName('', c.id)))
        // The new one is gone and nobody has the name: only a way back.
        if (c.name.substring(0, c.name.length - retiredName('', c.id).length) case final name when !names.contains(name))
          UnfinishedUpdate(oldId: c.id, name: name, canFinish: false, forward: false),
  ];
}
