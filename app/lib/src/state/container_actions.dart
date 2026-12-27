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

/// Reads the list and the details of container [id] again and waits for them,
/// for a short while. An action stays under way until then; the old state
/// would show again in between.
Future<void> refreshContainer(ProviderContainer container, String id) async {
  try {
    container.invalidate(containersProvider);
    container.invalidate(containerDetailProvider(id));
    await Future.wait([
      if (container.exists(containersProvider)) container.read(containersProvider.future),
      if (container.exists(containerDetailProvider(id))) container.read(containerDetailProvider(id).future),
    ]).timeout(const Duration(seconds: 5));
  } catch (_) {} // the screens show that themselves
}

/// Whether a container looks like the agent this app may be connected through;
/// the app cannot know for certain which one that is. The label tells it when
/// the image has another name, or lost its name because a newer one was pulled.
bool looksLikeAgent(String image, [Map<String, String> labels = const {}]) =>
    labels['org.opencontainers.image.title'] == 'docker-mobile-agent' ||
    image.split('@').first.split('/').last.split(':').first == 'docker-mobile-agent';
