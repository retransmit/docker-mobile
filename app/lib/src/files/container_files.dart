import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../api/docker_api_client.dart';
import 'listing.dart';
import 'tar.dart';

/// The largest file that is shown instead of downloaded.
const kMostToView = 256 * 1024;

/// What is in the folder [path] of a running container.
Future<Folder> readFolder(DockerApiClient client, String containerId, String path) async {
  for (final details in [true, false]) {
    final ({List<int> out, String err, int code}) run;
    try {
      run = await client.runCommand(containerId, listCommand(path, details: details), user: '0');
    } on DockerError catch (e) {
      if (_noShell(e.message)) throw const FolderException(FolderProblem.noShell);
      rethrow;
    }
    switch (run.code) {
      case 45:
        throw const FolderException(FolderProblem.notFound);
      case 46:
        throw const FolderException(FolderProblem.notAFolder);
      case 47:
        throw const FolderException(FolderProblem.notAllowed);
      case 126 || 127 when run.out.isEmpty || _noShell(latin1.decode(run.out)):
        throw const FolderException(FolderProblem.noShell);
    }
    final folder = parseListing(run.out);
    if (folder != null) return folder;
  }
  throw const FormatException('The container answered with something else than a list.');
}

bool _noShell(String message) =>
    message.contains('executable file not found') || message.contains('no such file or directory') && message.contains('exec');

/// The file at [path], through links. The entry has to be read or cancelled.
Future<(String path, TarEntry entry)> openFile(DockerApiClient client, String containerId, String path) async {
  var at = tidyPath(path);
  for (var i = 0; i < 10; i++) {
    final entry = await readSingle(client.readArchive(containerId, at));
    if (entry.kind != TarKind.link) return (at, entry);
    at = await _target(client, containerId, at, entry.target);
  }
  throw const TarException('The links lead in a circle.');
}

/// Where the link at [at] leads. A relative one counts from the folder it is
/// really in, and the way there can go through links itself.
Future<String> _target(DockerApiClient client, String containerId, String at, String target) async =>
    target.startsWith('/') ? tidyPath(target) : tidyPath(target, from: await _realFolder(client, containerId, parentOf(at)));

Future<String> _realFolder(DockerApiClient client, String containerId, String path) async {
  var links = 0;
  var done = '/';
  var left = path.split('/').where((p) => p.isNotEmpty).toList();
  while (left.isNotEmpty) {
    if (left.first == '..') {
      done = parentOf(done);
      left = left.sublist(1);
      continue;
    }
    final next = joinPath(done, left.first);
    final entry = await readSingle(client.readArchive(containerId, next));
    left = left.sublist(1);
    if (entry.kind != TarKind.link) {
      done = next;
      continue;
    }
    if (++links > 20) throw const TarException('The links lead in a circle.');
    if (entry.target.startsWith('/')) done = '/';
    left = [...entry.target.split('/').where((p) => p.isNotEmpty && p != '.'), ...left];
  }
  return done;
}

/// What [path] leads to in the end, to ask Docker for all of a folder: of a
/// link it would only give the link.
Future<String> followLinks(DockerApiClient client, String containerId, String path) async {
  final (at, entry) = await openFile(client, containerId, path);
  entry.drop();
  return at;
}

sealed class FileText {}

class ShownText extends FileText {
  final String text;
  ShownText(this.text);
}

class NotShown extends FileText {
  final String why;
  NotShown(this.why);
}

/// The text of a small file.
Future<FileText> readText(DockerApiClient client, String containerId, String path) async {
  final (_, entry) = await openFile(client, containerId, path);
  if (entry.kind == TarKind.folder) return NotShown('This is a folder.');
  if (entry.kind != TarKind.file) return NotShown('This is not a file with something to read in it.');
  if (entry.size > kMostToView) {
    entry.drop();
    return NotShown('It is too big to be shown here. Download it instead.');
  }
  final bytes = BytesBuilder();
  await entry.content.forEach(bytes.add);
  final all = bytes.takeBytes();
  if (all.contains(0)) return NotShown('This is not a text. Download it instead.');
  try {
    return ShownText(utf8.decode(all));
  } on FormatException {
    return NotShown('This is not a text. Download it instead.');
  }
}

/// The file in the folder of an upload.
const kPart = 'part';

/// The folder an upload goes to first. [id] is its number on the disk, its
/// rights, its owner and what kind of disk it is on: another folder of that
/// name has another one.
class Stage {
  final String name, id;
  const Stage(this.name, this.id);

  /// Whose the folder is. On a disk that knows no rights everything belongs
  /// to one owner, and Docker cannot unpack a file of another one there.
  int get uid => int.parse(id.split(' ')[2]);
  int get gid => int.parse(id.split(' ')[3]);

  /// Only root can enter it. Otherwise nothing is changed about the file any
  /// more once it is there, so it has to come with its final [mode].
  bool get isSafe => id.endsWith(' safe');
}

/// Goes into the folder `$2` in `$1` and makes sure that it is one of root
/// which nobody else can enter: then a program of the container can swap
/// nothing in there. On an ordinary disk anything else is refused.
///
/// USB sticks and Windows shares know no rights at all, and everybody can do
/// everything there anyway. Whether it is one of them says the kernel, not
/// the folder, or somebody could pretend: `$disk` is "plain" then, and empty
/// for a safe folder. A drive that turns root into somebody else has neither,
/// and gets no uploads.
const _go = r'''
umask 077
go() {
  top=$(pwd -P)
  top=${top%/}
  cd "./$1" || exit 50
  [ "$(pwd -P)" = "$top/$1" ] || exit 50
  set -- $(ls -di .) $(ls -ldn .)
  id="$1 $3 $5 $6 safe"
  case "$3 $5" in drwx--[-S]---*' 0') disk=; return ;; esac
  case $(stat -f -c %t . 2>/dev/null) in
    4d44 | 2011bab0 | 5346544e | 7366746e | ff534d42 | fe534d42 | 517b | 1021997) disk=plain ;;
    *) exit 52 ;;
  esac
  id="$1 $3 $5 $6 $disk"
}
cd -- "$1" || exit 47
''';

@visibleForTesting
const stageScript = '$_go' r'''
mkdir -m 700 "./$2" || exit 50
(go "$2"; echo "$id") || { code=$?; rmdir "./$2" 2>/dev/null; exit $code; }
''';

/// Into the folder that was made, and no other of that name.
const _enter = '$_go' r'''
go "$2"
[ "$id" = "$3" ] || exit 50
''';

/// Puts the part in the place of `$4`. Until then what was there is
/// untouched. `$5` is "new" when there was no such file, and "into" to keep
/// the file with its owner and mode; otherwise it gets `$6` and `$7`.
///
/// A file that is mounted by itself cannot be replaced, only written to; its
/// old content is kept until that is done. That one is opened first and
/// looked at then: whoever swaps its name afterwards changes nothing.
@visibleForTesting
const placeScript = '$_enter' r'''
t=../$4
f=/proc/$$/fd
[ -d "$t" ] && exit 48
[ -f part ] && [ ! -L part ] || exit 50
if [ "$5" = new ] && { [ -e "$t" ] || [ -L "$t" ]; }; then exit 49; fi
exec 3< part
[ -f $f/3 ] && [ "$(readlink $f/3)" = "$top/$2/part" ] || exit 50
# Into the folder above, not onto a name in it: a link of that name would
# lead somewhere else. That folder is the one we came from, whatever its
# name is by now.
place() {
  mkdir out && mv part "./out/$1" || exit 50
  mv -f "./out/$1" .. 2>/dev/null && { rmdir out; return 0; }
  mv "./out/$1" part && rmdir out
  return 1
}
done_() { rm -f part old; rmdir "../$1"; exit 0; }
if [ -n "$disk" ]; then
  place "$4" && done_ "$2"
  exit 50
fi
if [ "$5" != into ]; then
  chmod "$7" $f/3 && { [ "$6" = 0:0 ] || chown "$6" $f/3; } 2>/dev/null && place "$4" && done_ "$2"
fi
[ -f "$t" ] && [ ! -L "$t" ] || exit 50
exec 4<> "$t"
[ -f $f/4 ] && [ "$(readlink $f/4)" = "$top/$4" ] || exit 50
(set -C; cat < $f/4 > old) || exit 50
cat < $f/3 > $f/4 && done_ "$2"
if cat < old > $f/4; then exit 50; fi
exit 51
''';

const _dropScript = '$_enter' r'''
rm -f part old
(cd ./out 2>/dev/null && [ "$(pwd -P)" = "$top/$2/out" ] && rm -f "./$4")
[ ! -d out ] || rmdir out
rmdir "../$2"
''';

enum Placing {
  /// There was no file of this name, and there must not be one now.
  isNew,
  replace,

  /// Writes into the file that is there: for one whose owner is not known.
  into,
}

Future<({List<int> out, String err, int code})> _script(DockerApiClient client, String containerId, String script, List<String> arguments,
        {Duration timeout = const Duration(seconds: 30)}) =>
    client.runCommand(containerId, ['sh', '-c', script, 'sh', ...arguments], user: '0', timeout: timeout);

/// Makes a folder in [folder] that an upload goes to first. An upload must
/// not damage what is there when it is cut off.
Future<Stage> makeStage(DockerApiClient client, String containerId, String folder) async {
  final random = Random.secure();
  final name = '.upload-${[for (var i = 0; i < 8; i++) random.nextInt(16).toRadixString(16)].join()}';
  final run = await _script(client, containerId, stageScript, [folder, name]);
  if (run.code == 52) {
    throw const FileProblem('This folder is on a drive where the app cannot keep a file private while it arrives, '
        'such as some network drives. Put the file there on the server.');
  }
  final id = utf8.decode(run.out, allowMalformed: true).trim();
  if (run.code != 0 || !RegExp(r'^\d+ \S+ \d+ \d+ (safe|plain)$').hasMatch(id)) {
    throw FileProblem('Nothing can be put into this folder${run.err.isEmpty ? '.' : ': ${run.err}'}');
  }
  return Stage(name, id);
}

/// Puts what was uploaded to [stage] in its place as [name].
Future<void> placeUpload(DockerApiClient client, String containerId, String folder, Stage stage, String name,
    {required Placing how, String owner = '0:0', int mode = 0x1a4}) async {
  final run = await _script(client, containerId, placeScript,
      [folder, stage.name, stage.id, name, switch (how) { Placing.isNew => 'new', Placing.replace => '', Placing.into => 'into' }, owner, mode.toRadixString(8)],
      timeout: const Duration(minutes: 5));
  final why = run.err.isEmpty ? '' : '\n${run.err}';
  switch (run.code) {
    case 0:
      return;
    case 48:
      throw const FileProblem('There is a folder of this name.');
    case 49:
      throw const FileProblem('A file of this name has come up in the container in the meantime. It was left alone.');
    case 51:
      throw FileProblem(
          'The container could not write the file, and not put the old content back either. '
          'Both are in ${joinPath(folder, stage.name)}: the old content as "old", the new one as "$kPart".$why',
          keepStage: true);
    default:
      throw FileProblem('The container could not put the file in its place. What was there is as it was.$why');
  }
}

/// Takes away what an upload left that did not get to its end.
Future<void> removeStage(DockerApiClient client, String containerId, String folder, Stage stage, String name) async {
  final run = await _script(client, containerId, _dropScript, [folder, stage.name, stage.id, name], timeout: const Duration(seconds: 10));
  if (run.code != 0) throw const FileProblem('The folder of the upload is still there.');
}

class FileProblem implements Exception {
  final String message;

  /// The folder of the upload has the only copy of something.
  final bool keepStage;
  const FileProblem(this.message, {this.keepStage = false});
  @override
  String toString() => message;
}
