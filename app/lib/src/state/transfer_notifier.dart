import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/docker_api_client.dart';
import '../files/container_files.dart';
import '../files/listing.dart';
import '../files/tar.dart';
import '../lock/app_lock.dart';
import '../phone/phone.dart';
import '../ui/update_screen.dart' show keepAwakeProvider;
import 'providers.dart';

enum TransferPhase { running, done, failed, stopped }

class Transfer {
  final String title;
  final TransferPhase phase;
  final int moved;

  /// Null when Docker does not say, as with a folder.
  final int? total;
  final String? message;
  const Transfer({required this.title, required this.phase, this.moved = 0, this.total, this.message});

  double? get part => total == null || total == 0 ? null : (moved / total!).clamp(0, 1).toDouble();
}

class _Stopped implements Exception {}

/// Why a file of the phone cannot get [name] in a container, or null.
String? whyNotName(String name) =>
    name.isEmpty || name == '.' || name == '..' || name.contains(RegExp(r'[/\x00-\x1f\x7f]'))
        ? 'This name cannot be used in a container.'
        : name.length > 200
            ? 'This name is too long.'
            : null;

/// A name for the phone from one a container gave.
String safeName(String name) {
  final plain = name.replaceAll(RegExp(r'[/\\:*?"<>|\x00-\x1f\x7f\u200e\u200f\u202a-\u202e\u2066-\u2069]'), '_').trim();
  final cut = plain.length > 120 ? plain.substring(plain.length - 120) : plain;
  return cut.isEmpty || cut.replaceAll('.', '').isEmpty ? 'file' : cut;
}

/// Moves files between a container and the phone, one job at a time. It
/// belongs to the connection, not to the page.
class TransferNotifier extends StateNotifier<Transfer?> {
  final DockerApiClient? Function() _client;
  final Phone _phone;

  /// A dialog of the phone opens; false when it did not after all.
  final void Function(bool opens) _opensDialog;
  final void Function(bool on) _keepAwake;
  TransferNotifier({required this._client, required this._phone, required this._opensDialog, required this._keepAwake}) : super(null);

  Completer<void> _stop = Completer<void>();
  DateTime _shown = DateTime(0);

  bool get busy => state?.phase == TransferPhase.running;

  void stop() {
    if (!_stop.isCompleted) _stop.complete();
  }

  void clear() {
    if (!busy) state = null;
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }

  void _show(Transfer t) {
    if (mounted) state = t;
  }

  /// Not with every piece: the screen has better things to do.
  void _moved(String title, int moved, int? total) {
    final now = DateTime.now();
    if (now.difference(_shown) < const Duration(milliseconds: 100) && moved != total) return;
    _shown = now;
    _show(Transfer(title: title, phase: TransferPhase.running, moved: moved, total: total));
  }

  Future<void> _run(String title, String done, Future<String?> Function(DockerApiClient client) job) async {
    final client = _client();
    if (busy || client == null) return;
    _stop = Completer<void>();
    _show(Transfer(title: title, phase: TransferPhase.running));
    _keepAwake(true);
    try {
      final note = await job(client);
      _show(Transfer(title: done, phase: TransferPhase.done, message: note));
    } on _Stopped {
      _show(Transfer(title: title, phase: TransferPhase.stopped, message: 'Stopped. Nothing half is left behind.'));
    } catch (e) {
      _show(Transfer(title: title, phase: TransferPhase.failed, message: '$e'));
    } finally {
      _keepAwake(false);
    }
  }

  /// Saves the file at [path] on the phone, or a [folder] as an archive.
  Future<void> download(String containerId, String path, {bool folder = false}) async {
    if (busy) return;
    final name = safeName(folder ? '${path == '/' ? 'container' : nameOf(path)}.tar' : nameOf(path));
    _opensDialog(true);
    final String? uri;
    try {
      uri = await _phone.saveAs(name);
    } on PhoneException catch (e) {
      _opensDialog(false);
      return _show(Transfer(title: name, phase: TransferPhase.failed, message: e.message));
    }
    if (uri == null) return;
    final to = uri;
    Future<void> takeAway() => _phone.deleteIfEmpty(to).catchError((Object _) {});
    // While the dialog was open the connection can have ended.
    if (!mounted || _client() == null) {
      await takeAway();
      return _show(Transfer(title: name, phase: TransferPhase.failed, message: 'The connection ended.'));
    }
    await _run('Downloading $name', 'Downloaded $name', (client) async {
      // Nothing on the phone is touched before Docker has begun to answer.
      final (StreamIterator<List<int>> pieces, int? total) source;
      final PhoneWriter writer;
      try {
        source = await _begin(client, containerId, path, folder: folder);
        try {
          writer = await _phone.write(to);
        } catch (_) {
          source.$1.cancel().ignore();
          rethrow;
        }
      } catch (_) {
        await takeAway();
        rethrow;
      }
      final (pieces, total) = source;
      // One listener for the whole job: one with every piece would add up.
      unawaited(_stop.future.then((_) => pieces.cancel().ignore()));
      try {
        var moved = 0;
        while (await pieces.moveNext()) {
          if (_stop.isCompleted) break;
          await writer.write(pieces.current);
          moved += pieces.current.length;
          _moved('Downloading $name', moved, total);
        }
        if (_stop.isCompleted) throw _Stopped();
        await writer.finish();
        return null;
      } catch (_) {
        await writer.discard().catchError((Object _) {});
        rethrow;
      } finally {
        pieces.cancel().ignore();
      }
    });
  }

  /// Asks Docker for a file, or for all of a folder.
  Future<(StreamIterator<List<int>>, int?)> _begin(DockerApiClient client, String containerId, String path, {required bool folder}) async {
    if (folder) {
      final at = await _orStopped(followLinks(client, containerId, path));
      return (StreamIterator(wholeArchive(client.readArchive(containerId, at))), null);
    }
    final opening = openFile(client, containerId, path);
    final TarEntry entry;
    try {
      (_, entry) = await _orStopped(opening);
    } on _Stopped {
      // It may still come, and nobody would read it.
      opening.then((late) => late.$2.drop()).ignore();
      rethrow;
    }
    if (entry.kind != TarKind.file) throw const FileProblem('This is not a file.');
    return (StreamIterator(entry.content), entry.size);
  }

  /// For a few steps of a job, not for each piece of a file.
  Future<T> _orStopped<T>(Future<T> step) => Future.any([step, _stop.future.then<T>((_) => throw _Stopped())]);

  Future<List<PhoneFile>> choose() async {
    if (busy) return const [];
    _opensDialog(true);
    try {
      return await _phone.openFiles();
    } on PhoneException catch (e) {
      _opensDialog(false);
      _show(Transfer(title: 'Upload', phase: TransferPhase.failed, message: e.message));
      return const [];
    }
  }

  /// Puts [files] into [folder]. Those in [replaced] are there already and
  /// keep their owner and their mode.
  Future<void> upload(String containerId, String folder, List<PhoneFile> files, {Map<String, FileEntry> replaced = const {}}) {
    final what = files.length == 1 ? files.single.name : '${files.length} files';
    return _run('Uploading $what', 'Uploaded $what', (client) async {
      var n = 0;
      for (final f in files) {
        n++;
        final title = files.length == 1 ? 'Uploading ${f.name}' : 'Uploading ${f.name} ($n of ${files.length})';
        if (_stop.isCompleted) throw _Stopped();
        _shown = DateTime(0);
        _moved(title, 0, null);
        final PhoneReader reader;
        try {
          reader = await _phone.read(f.uri);
        } catch (e) {
          throw FileProblem('${f.name}: $e');
        }
        final size = reader.size;
        final old = replaced[f.name];
        final known = old == null || old.mode != null && old.uid != null && old.gid != null;
        var moved = 0;
        Stage? stage;
        try {
          final at = stage = await makeStage(client, containerId, folder);
          await client.writeArchive(
            containerId,
            joinPath(folder, at.name),
            tar: tarOf(
              name: kPart,
              size: size,
              // Root alone, until it is in its place.
              mode: at.isSafe || old != null && old.mode == null ? 0x180 : (old?.mode ?? 0x1a4) & 0x1ff,
              uid: at.uid,
              gid: at.gid,
              changed: DateTime.now(),
              content: reader.content.map((piece) {
                moved += piece.length;
                _moved(title, moved, size);
                return piece;
              }),
            ),
            length: tarLength(kPart, size),
            cancel: _stop.future,
          );
          await placeUpload(client, containerId, folder, at, f.name,
              how: old == null ? Placing.isNew : known ? Placing.replace : Placing.into,
              owner: '${old?.uid ?? 0}:${old?.gid ?? 0}',
              mode: old?.mode ?? 0x1a4);
        } catch (e) {
          if (e is FileProblem && e.keepStage) throw FileProblem('${f.name}: $e', keepStage: true);
          // Another way to the server may be there by now.
          var left = '';
          if (stage != null) {
            try {
              await removeStage(_client() ?? client, containerId, folder, stage, f.name);
            } catch (_) {
              left = '\nA part of it may be left there, in the hidden folder ${stage.name}.';
            }
          }
          if (_stop.isCompleted && left.isEmpty) throw _Stopped();
          throw FileProblem('${f.name}: $e$left${n > 1 ? '\nThe ${n - 1} before it arrived.' : ''}');
        } finally {
          unawaited(reader.close().catchError((Object _) {}));
        }
      }
      return files.every((f) => replaced.containsKey(f.name)) ? null : 'New files belong to root in the container and can be read by everyone there.';
    });
  }
}

final transferProvider = StateNotifierProvider<TransferNotifier, Transfer?>((ref) {
  ref.watch(connectionScopeProvider);
  return TransferNotifier(
    client: () => currentClient(ref),
    phone: ref.watch(phoneProvider),
    opensDialog: (opens) => ref.read(appLockProvider.notifier).opensDialog(opens),
    keepAwake: ref.watch(keepAwakeProvider),
  );
});
