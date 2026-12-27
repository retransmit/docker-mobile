import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/docker_api_client.dart';
import '../api/models/docker_container.dart';
import '../update/recreate.dart';
import 'providers.dart';

/// Whether there is a newer image than the one a container runs.
sealed class UpdateState {
  const UpdateState();
}

class UpToDate extends UpdateState {
  final String digest;
  const UpToDate(this.digest);
}

class UpdateAvailable extends UpdateState {
  final String have, newest;

  /// The newer image is on the server already, under the container's name for it.
  final bool downloaded;
  const UpdateAvailable({required this.have, required this.newest, required this.downloaded});
}

class CannotCheck extends UpdateState {
  final String reason;

  /// Downloading can work all the same.
  final bool canPull;
  const CannotCheck(this.reason, {required this.canPull});
}

/// [ref] with the tag Docker takes when there is none.
String withTag(String ref) => ref.contains('@') || ref.split('/').last.contains(':') ? ref : '$ref:latest';

String shortDigest(String digest) {
  final hex = digest.split(':').last;
  return hex.length > 12 ? hex.substring(0, 12) : hex;
}

List<String> _digests(Map<String, dynamic> image) =>
    [for (final d in (image['RepoDigests'] as List? ?? const []).cast<String>()) d.split('@').last];

/// Asks the registry, through Docker, for the newest image called [ref] and
/// compares it with the one a container runs, [imageId]. Downloads nothing.
Future<UpdateState> checkImage(DockerApiClient client, {required String ref, required String imageId}) async {
  if (isFixedImage(ref, imageId)) {
    return const CannotCheck('The image is fixed by digest or id.', canPull: false);
  }
  final Map<String, dynamic> mine;
  try {
    mine = await client.inspectImageRaw(imageId);
  } on DockerError catch (e) {
    return CannotCheck(e.statusCode == 404 ? 'The image it runs is gone from the server.' : '$e', canPull: false);
  }
  final have = _digests(mine);
  String shown(List<String> digests, String id) => digests.isEmpty ? id : digests.first;

  String? newest;
  DockerError? refused;
  try {
    newest = await client.distributionDigest(withTag(ref));
    if (have.contains(newest)) return UpToDate(newest);
  } on DockerError catch (e) {
    refused = e;
  }

  Map<String, dynamic>? named;
  try {
    named = await client.inspectImageRaw(withTag(ref));
  } on DockerError {
    // The name is not on the server any more.
  }
  final moved = named != null && named['Id'] != mine['Id'];
  if (moved && (newest == null || _digests(named).contains(newest))) {
    return UpdateAvailable(
        have: shown(have, imageId), newest: newest ?? shown(_digests(named), named['Id'] as String), downloaded: true);
  }
  if (newest != null) return UpdateAvailable(have: shown(have, imageId), newest: newest, downloaded: false);
  return CannotCheck('$refused', canPull: !const {401, 403, 404}.contains(refused!.statusCode));
}

/// What a look at all containers has found so far.
class UpdateMarks {
  /// The ids of the containers there is a newer image for.
  final Set<String> updates;
  final bool running;
  final int done, total;
  const UpdateMarks({this.updates = const {}, this.running = false, this.done = 0, this.total = 0});
}

class UpdateMarksNotifier extends StateNotifier<UpdateMarks> {
  final DockerApiClient? Function() _client;
  int _run = 0;
  UpdateMarksNotifier(this._client) : super(const UpdateMarks());

  /// Looks for every image that containers use, each once and three at a
  /// time. Returns what to tell the user, or null when it was stopped.
  Future<String?> checkAll() async {
    if (state.running) return null;
    final run = ++_run;
    bool stopped() => !mounted || run != _run;
    state = UpdateMarks(updates: state.updates, running: true);
    try {
      final client = _client();
      if (client == null) throw const DockerError(DockerErrorKind.unknown, 'Not connected');
      final groups = <(String, String), List<String>>{};
      for (final c in await client.listContainers()) {
        final ref = await _refOf(client, c);
        if (stopped()) return null;
        if (!isFixedImage(ref, c.imageId)) (groups[(withTag(ref), c.imageId)] ??= []).add(c.id);
      }
      if (stopped()) return null;
      final updates = <String>{};
      var current = 0, failed = 0, done = 0;
      void show() => state = UpdateMarks(updates: {...updates}, running: true, done: done, total: groups.length);
      show();
      final waiting = groups.entries.iterator;
      Future<void> worker() async {
        while (!stopped() && waiting.moveNext()) {
          final MapEntry(key: (ref, imageId), value: ids) = waiting.current;
          // The newest client: the session can have reconnected meanwhile.
          final now = _client();
          final found = now == null
              ? const CannotCheck('Not connected', canPull: false)
              : await checkImage(now, ref: ref, imageId: imageId);
          if (stopped()) return;
          switch (found) {
            case UpdateAvailable():
              updates.addAll(ids);
            case UpToDate():
              current += ids.length;
            case CannotCheck():
              failed += ids.length;
          }
          done++;
          show();
        }
      }

      await Future.wait([for (var i = 0; i < 3; i++) worker()]);
      if (stopped()) return null;
      state = UpdateMarks(updates: updates);
      final n = updates.length;
      return [
        n == 0 ? 'No updates' : '$n ${n == 1 ? 'update' : 'updates'}',
        if (current > 0) '$current up to date',
        if (failed > 0) '$failed could not be checked',
      ].join(', ');
    } catch (e) {
      if (stopped()) return null;
      state = UpdateMarks(updates: state.updates);
      return 'Could not check: $e';
    }
  }

  /// The list shows a bare id once the name has moved on to a newer image.
  static Future<String> _refOf(DockerApiClient client, DockerContainer c) async {
    if (!isFixedImage(c.image, c.imageId)) return c.image;
    try {
      return (await client.inspectContainer(c.id)).image;
    } on DockerError {
      return c.image;
    }
  }

  void cancel() {
    _run++;
    state = UpdateMarks(updates: state.updates);
  }

  /// Container [id] was updated or removed.
  void forget(String id) => state = UpdateMarks(
      updates: {...state.updates}..remove(id), running: state.running, done: state.done, total: state.total);
}

/// The marks last until the connection is a new one.
final updateMarksProvider = StateNotifierProvider<UpdateMarksNotifier, UpdateMarks>((ref) {
  ref.watch(connectionScopeProvider);
  return UpdateMarksNotifier(() => currentClient(ref));
});
