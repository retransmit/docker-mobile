import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'providers.dart';

/// Runs actions on containers and keeps what is under way, so that every
/// screen that shows a container agrees about it.
class ContainerActions extends StateNotifier<Map<String, List<String>>> {
  ContainerActions() : super(const {});

  /// [doing] ("Stopping...") is under way for container [id] until [action]
  /// is done. A failure is passed on.
  Future<void> run(String id, String doing, Future<void> Function() action) async {
    state = {...state, id: [...?state[id], doing]};
    try {
      await action();
    } finally {
      // The connection it ran on can be gone, and this notifier with it.
      if (mounted) {
        final left = [...?state[id]]..remove(doing);
        state = left.isEmpty ? ({...state}..remove(id)) : {...state, id: left};
      }
    }
  }
}

/// Container id to what is under way, the latest last. A new connection
/// starts with nothing.
final containerActionsProvider = StateNotifierProvider<ContainerActions, Map<String, List<String>>>((ref) {
  ref.watch(connectionScopeProvider);
  return ContainerActions();
});

/// Whether [image] is named like the agent this app may be connected through.
/// The app cannot know for certain which container that is.
bool looksLikeAgent(String image) =>
    image.split('@').first.split('/').last.split(':').first == 'docker-mobile-agent';
