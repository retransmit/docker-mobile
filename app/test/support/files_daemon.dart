import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:docker_mobile/src/api/docker_error.dart';
import 'package:docker_mobile/src/files/tar.dart';
import 'package:docker_mobile/src/phone/phone.dart';
import 'package:http/http.dart' as http;

import 'fake_transport.dart';

/// One running container with files in it. It understands the commands the
/// app sends by what they are for, not by running them.
class FilesDaemon extends FakeTransport {
  /// Path to what is in it; null is a folder.
  final files = <String, List<int>?>{'/': null, '/srv': null};
  final owner = <String, String>{};

  /// Links by their path; what they lead to is in [files].
  final links = <String, String>{};

  /// The container has no `stat`.
  bool noStat = false;

  /// What making the folder of an upload ends with instead.
  int? stageCode;

  /// What the script that puts an upload in place ends with instead.
  int? placeCode;

  /// How often the folder of an upload was taken away.
  int dropped = 0;

  /// How each upload was put in place.
  final placed = <String>[];
  bool running = true, shell = true;
  List<Map<String, Object>> mounts = [];
  final _runs = <String, List<String>>{};
  final _codes = <String, int>{};

  /// How many bytes of a body come before the connection goes; for uploads
  /// what came is kept, as Docker does.
  int? cutAfter;
  bool down = false;

  /// Waits in the middle of a download or an upload.
  Future<void>? hold;

  FilesDaemon() {
    onGet('/containers/c/json', (_) => http.Response(jsonEncode({
          'Id': 'c', 'Name': '/web', 'Config': {'Image': 'x', 'WorkingDir': '/srv'}, 'HostConfig': {}, 'Mounts': mounts, //
          'State': {'Status': running ? 'running' : 'exited', 'Running': running},
        }), 200));
    onPost('/containers/c/exec', (call) {
      if (!running) return http.Response('{"message":"container c is not running"}', 409);
      final id = 'e${_runs.length}';
      _runs[id] = ((call.body! as Map)['Cmd'] as List).cast<String>();
      return http.Response('{"Id":"$id"}', 201);
    });
    onPostStream(RegExp(r'^/exec/\w+/start$'), (call) => Stream.value(_run(call.path.split('/')[2])));
    onGet(RegExp(r'^/exec/\w+/json$'), (call) => http.Response('{"Running":false,"ExitCode":${_codes[call.path.split('/')[2]]}}', 200));
  }

  List<List<String>> get commands => _runs.values.toList();
  static List<int> _frame(List<int> out, {int type = 1}) =>
      [type, 0, 0, 0, ...(Uint8List(4)..buffer.asByteData().setUint32(0, out.length)), ...out];

  List<int> _run(String id) {
    final cmd = _runs[id]!;
    void code(int c) => _codes[id] = c;
    code(0);
    if (!shell) {
      code(127);
      return _frame(utf8.encode('OCI runtime exec failed: exec: "sh": executable file not found in \$PATH'));
    }
    if (cmd[2].contains('mkdir -m 700')) {
      if (stageCode != null) {
        code(stageCode!);
        return const [];
      }
      files['${cmd[4]}/${cmd[5]}'] = null;
      return _frame(utf8.encode('77 drwx------ 0 0 safe\n'));
    }
    if (cmd[2].contains('= "\$3" ]') && cmd[6] != '77 drwx------ 0 0 safe') throw StateError('another folder');
    if (cmd[2].contains('(cd ./out')) {
      dropped++;
      files.removeWhere((path, _) => path.startsWith('${cmd[4]}/${cmd[5]}'));
      return const [];
    }
    if (cmd[2].contains('place()')) {
      final stage = '${cmd[4]}/${cmd[5]}', name = '${cmd[4]}/${cmd[7]}';
      placed.add(cmd[8]);
      if (placeCode != null) {
        code(placeCode!);
        return const [];
      }
      if (cmd[8] == 'new' && files.containsKey(name)) {
        code(49);
        return const [];
      }
      files[name] = files.remove('$stage/part');
      files.remove(stage);
      if (owner.remove('$stage/part') != '0:0 600') throw StateError('anybody could read the part');
      if (cmd[8] != 'into') owner[name] = '${cmd[9]} ${cmd[10]}';
      return const [];
    }
    final path = cmd[4];
    if (!files.containsKey(path)) code(45);
    if (files.containsKey(path) && files[path] != null) code(46);
    if (_codes[id] != 0) return const [];
    final prefix = path == '/' ? '/' : '$path/';
    final names = [for (final f in files.keys) if (f != '/' && f.startsWith(prefix) && !f.substring(prefix.length).contains('/')) f.substring(prefix.length)];
    return _frame(utf8.encode('DM1 ${names.length} 0\n'
        '${names.isEmpty ? '' : '${names.map((n) => '$n\u0000').join()}${names.map((n) {
            final f = files['$prefix$n'];
            if (noStat) return cmd[5].isEmpty ? '${f == null ? '4000' : '8000'}\n' : '';
            return '${f == null ? '41ed' : '81a0'} ${f?.length ?? 0} 1600000000 7 8\n';
          }).join()}LINKS\n'}'));
  }

  int opened = 0;

  /// Gives a file in the place of every folder, to have something to count.
  bool wholeFolders = false;

  static Uint8List _entry(String type, [String target = '']) {
    final h = Uint8List(1536)..setAll(0, ascii.encode('x'));
    h
      ..setAll(124, ascii.encode('00000000000'))
      ..[156] = type.codeUnitAt(0)
      ..setAll(157, utf8.encode(target))
      ..fillRange(148, 156, 32);
    final sum = h.take(512).fold<int>(0, (a, b) => a + b);
    return h..setAll(148, ascii.encode('${sum.toRadixString(8).padLeft(6, '0')}\u0000 '));
  }

  static Uint8List linkArchive(String target) => _entry('2', target);
  static Uint8List folderArchive() => _entry('5');

  static const _gone = DockerError(DockerErrorKind.network, 'connection lost');

  @override
  Future<http.Response> post(String path, {Map<String, String>? query, Object? body, Map<String, String>? headers}) =>
      down ? Future.error(_gone) : super.post(path, query: query, body: body, headers: headers);

  @override
  Stream<List<int>> stream(String path, {Map<String, String>? query}) async* {
    if (!path.endsWith('/archive')) {
      yield* super.stream(path, query: query);
      return;
    }
    calls.add(RecordedCall('STREAM', path, query: query));
    if (down) throw _gone;
    final at = query!['path']!;
    opened++;
    final content = files[at];
    if (links[at] case final target?) {
      yield linkArchive(target);
      return;
    }
    if (!files.containsKey(at)) throw const DockerError(DockerErrorKind.notFound, 'Could not find the file', statusCode: 404);
    if (content == null && !wholeFolders) {
      yield folderArchive();
      return;
    }
    final all = <int>[];
    await tarOf(name: at.split('/').last, size: (content ?? const []).length, content: Stream.value(content ?? const []), changed: DateTime.utc(2021))
        .forEach(all.addAll);
    for (var i = 0; i < all.length; i += 1000) {
      if (cutAfter != null && i >= cutAfter!) throw _gone;
      yield all.sublist(i, (i + 1000).clamp(0, all.length));
      if (i == 1000) await hold;
    }
  }

  @override
  Future<http.Response> put(String path,
      {Map<String, String>? query, required Stream<List<int>> body, required int length, Future<void>? cancel}) async {
    calls.add(RecordedCall('PUT', path, query: query));
    if (down) throw _gone;
    var stopped = false;
    unawaited(cancel?.then((_) => stopped = true));
    final got = <int>[];
    void keep() {
      // Docker writes the file while it comes.
      final name = utf8.decode(got.sublist(0, 100)).replaceAll('\u0000', '');
      files['${query!['path']}/$name'] = got.sublist(512);
    }

    await for (final chunk in body) {
      got.addAll(chunk);
      await Future<void>.delayed(Duration.zero);
      if (got.length > 512) await Future.any([hold ?? Future.value(), cancel ?? Completer<void>().future]);
      if (stopped || cutAfter != null && got.length > cutAfter!) {
        keep();
        if (!stopped) down = true;
        throw stopped ? const DockerError(DockerErrorKind.unknown, 'The upload was stopped') : _gone;
      }
    }
    if (got.length != length) throw StateError('$length bytes were promised, ${got.length} came');
    final entry = await readSingle(Stream.value(got));
    final name = utf8.decode(got.sublist(0, 100)).replaceAll('\u0000', '');
    final at = '${query!['path']}/$name';
    files[at] = [for (final c in await entry.content.toList()) ...c];
    String field(int from) => int.parse(ascii.decode(got.sublist(from, from + 7)), radix: 8).toRadixString(from == 100 ? 8 : 10);
    owner[at] = '${field(108)}:${field(116)} ${field(100)}';
    return http.Response('', 200);
  }
}

class FakePhone extends Phone {
  /// Uri to content; a file being written is in here from the start.
  final saved = <String, List<int>>{};
  final toOpen = <PhoneFile, List<int>>{};
  final deleted = <String>[];
  bool cancelDialog = false;
  bool noDialog = false;

  /// Files that are open for reading.
  int reading = 0;
  int? full;
  String? asked;

  @override
  Future<bool> hideInRecents(bool hide) async => false;

  @override
  Future<String?> saveAs(String name) async {
    asked = name;
    if (noDialog) throw const PhoneException('This phone has no app to choose files with.');
    if (cancelDialog) return null;
    saved.putIfAbsent('content://$name', () => []);
    return 'content://$name';
  }

  @override
  Future<List<PhoneFile>> openFiles() async => toOpen.keys.toList();

  @override
  Future<PhoneWriter> write(String uri) async {
    saved[uri] = [];
    return _FakeWriter(this, uri);
  }

  void _delete(String uri) {
    saved.remove(uri);
    deleted.add(uri);
  }

  @override
  Future<void> deleteIfEmpty(String uri) async {
    if (saved[uri]!.isEmpty) _delete(uri);
  }

  @override
  Future<PhoneReader> read(String uri) async {
    final content = toOpen.entries.singleWhere((e) => e.key.uri == uri).value;
    Stream<List<int>> pieces() async* {
      for (var i = 0; i < content.length; i += 500) {
        yield content.sublist(i, (i + 500).clamp(0, content.length));
      }
    }

    reading++;
    return PhoneReader(size: content.length, content: pieces(), close: () async => reading--);
  }
}

class _FakeWriter implements PhoneWriter {
  final FakePhone phone;
  final String uri;
  _FakeWriter(this.phone, this.uri);
  @override
  Future<void> write(List<int> bytes) async {
    phone.saved[uri]!.addAll(bytes);
    if (phone.full != null && phone.saved[uri]!.length > phone.full!) throw const PhoneException('There is no room left on the phone.');
  }

  @override
  Future<void> finish() async {}
  @override
  Future<void> discard() async => phone._delete(uri);
}
