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
  final void Function() _opensDialog;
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
    _opensDialog();
    final String? uri;
    try {
      uri = await _phone.saveAs(name);
    } on PhoneException catch (e) {
      return _show(Transfer(title: name, phase: TransferPhase.failed, message: e.message));
    }
    if (uri == null) return;
    final to = uri;
    // While the dialog was open the connection can have ended.
    if (!mounted || _client() == null) {
      await _phone.delete(to).catchError((Object _) {});
      return _show(Transfer(title: name, phase: TransferPhase.failed, message: 'The connection ended.'));
    }
    await _run('Downloading $name', 'Downloaded $name', (client) async {
      final PhoneWriter writer;
      try {
        writer = await _phone.write(to);
      } catch (_) {
        await _phone.delete(to).catchError((Object _) {});
        rethrow;
      }
      StreamIterator<List<int>>? pieces;
      try {
        int? total;
        if (folder) {
          pieces = StreamIterator(wholeArchive(client.readArchive(containerId, path)));
        } else {
          final (_, entry) = await _orStopped(openFile(client, containerId, path));
          if (entry.kind != TarKind.file) throw const TarException('This is not a file.');
          total = entry.size;
          pieces = StreamIterator(entry.content);
        }
        var moved = 0;
        while (await _orStopped(pieces.moveNext())) {
          await writer.write(pieces.current);
          moved += pieces.current.length;
          _moved('Downloading $name', moved, total);
        }
        await writer.finish();
        return null;
      } catch (_) {
        await writer.discard().catchError((Object _) {});
        rethrow;
      } finally {
        unawaited(pieces?.cancel());
      }
    });
  }

  Future<T> _orStopped<T>(Future<T> step) =>
      Future.any([step, _stop.future.then<T>((_) => throw _Stopped())]);

  Future<List<PhoneFile>> choose() async {
    if (busy) return const [];
    _opensDialog();
    try {
      return await _phone.openFiles();
    } on PhoneException catch (e) {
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
        final (size, content) = await _phone.read(f.uri);
        final old = replaced[f.name];
        var moved = 0;
        try {
          await client.writeArchive(
            containerId,
            folder,
            tar: tarOf(
              name: partName(f.name),
              size: size,
              mode: old?.mode ?? 0x1a4,
              uid: old?.uid ?? 0,
              gid: old?.gid ?? 0,
              changed: DateTime.now(),
              content: content.map((piece) {
                moved += piece.length;
                _moved(title, moved, size);
                return piece;
              }),
            ),
            length: tarLength(partName(f.name), size),
            cancel: _stop.future,
          );
          await placeUpload(client, containerId, folder, f.name);
        } catch (e) {
          // Another way to the server may be there by now.
          var left = '';
          try {
            await removePart(_client() ?? client, containerId, folder, f.name);
          } catch (_) {
            left = '\nA part of it may be left there, called ${partName(f.name)}.';
          }
          if (_stop.isCompleted && left.isEmpty) throw _Stopped();
          throw FileProblem('${f.name}: $e$left${n > 1 ? '\nThe ${n - 1} before it arrived.' : ''}');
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
    opensDialog: () => ref.read(appLockProvider.notifier).opensDialog(),
    keepAwake: ref.watch(keepAwakeProvider),
  );
});
