import '../api/models/docker_container.dart';
import '../state/container_view.dart';
import 'recreate.dart';
import 'update_steps.dart';

/// An update whose old and new container are both still there.
class UnfinishedUpdate {
  final String oldId, freshId, name;

  /// Finishing is the likely wish: the new one is under way or running.
  final bool forward;
  const UnfinishedUpdate({required this.oldId, required this.freshId, required this.name, required this.forward});
}

/// Seen from the container list alone, so by any phone and after a crash.
List<UnfinishedUpdate> unfinishedUpdates(List<DockerContainer> all) {
  final byId = {for (final c in all) c.id: c};
  return [
    for (final fresh in all)
      if (byId[fresh.labels[kReplacesLabel]] case final old?)
        if (fresh.labels[kNameLabel] case final name?)
          UnfinishedUpdate(
            oldId: old.id,
            freshId: fresh.id,
            name: name,
            // With the old one running under its name nothing has begun.
            forward: isRunning(fresh) || old.name == retiredName(name, old.id),
          ),
  ];
}
