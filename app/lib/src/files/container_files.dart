import 'dart:async';
import 'dart:convert';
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

/// What an upload is called until all of it is there.
String partName(String name) {
  final part = '.$name.upload-part';
  return part.length > 200 ? '.${name.hashCode.toUnsigned(32)}.upload-part' : part;
}

/// Puts the part `$2` in the place of `$3`. Until then what was there is
/// untouched. A file that is mounted by itself cannot be replaced, only
/// written to; its old content is kept beside it until that is done.
/// Others in the container must not read or bend what is on the way: it can
/// be a file with passwords.
/// The part comes as a file of root that nobody else may read; `$5` and
/// `$6` are the owner and the mode it gets in its place.
/// `$4` is "new" when there was no such file, and "into" to keep the file
/// with its owner and mode.
///
/// For the writing, the files are opened first and then looked at: whoever
/// swaps a name for a link afterwards changes nothing any more. `/proc` says
/// what was really opened, and opening that again leads to the same file.
@visibleForTesting
const placeScript = r'''
umask 077
cd -- "$1" || exit 47
[ -d "$3" ] && exit 48
[ -f "$2" ] && [ ! -L "$2" ] || exit 50
if [ "$4" = new ] && { [ -e "$3" ] || [ -L "$3" ]; }; then exit 49; fi
here=$(pwd -P)
here=${here%/}
f=/proc/$$/fd
is() { [ "$(readlink "$f/$1")" = "$here/${2#./}" ]; }
exec 3< "$2"
is 3 "$2" && [ -O $f/3 ] || exit 50
if [ "$4" != into ]; then
  chmod "$6" $f/3 && { [ "$5" = 0:0 ] || chown "$5" $f/3; } && mv -f -- "$2" "$3" 2>/dev/null && exit 0
fi
[ -f "$3" ] && [ ! -L "$3" ] || exit 50
rm -f -- "$2.old"
set -C
exec 4<> "$3" 5> "$2.old"
set +C
is 4 "$3" && is 5 "$2.old" || exit 50
cat < $f/4 >&5 || { rm -f -- "$2.old"; exit 50; }
if cat < $f/3 > $f/4; then rm -f -- "$2" "$2.old"; exit 0; fi
if cat < $f/5 > $f/4; then rm -f -- "$2.old"; exit 50; fi
exit 51
''';

enum Placing {
  /// There was no file of this name, and there must not be one now.
  isNew,
  replace,

  /// Writes into the file that is there: for one whose owner is not known.
  into,
}

Future<void> placeUpload(DockerApiClient client, String containerId, String folder, String name,
    {required Placing how, String owner = '0:0', int mode = 0x1a4}) async {
  final run = await client.runCommand(
      containerId,
      ['sh', '-c', placeScript, 'sh', folder, './${partName(name)}', './$name', switch (how) { Placing.isNew => 'new', Placing.replace => '', Placing.into => 'into' }, owner, mode.toRadixString(8)],
      user: '0', timeout: const Duration(minutes: 5));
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
          'The old content is in ${partName(name)}.old, the new one in ${partName(name)}, both in $folder.$why',
          keepPart: true);
    default:
      throw FileProblem('The container could not put the file in its place. What was there is as it was.$why');
  }
}

/// Takes away what an upload left that did not get to its end.
Future<void> removePart(DockerApiClient client, String containerId, String folder, String name) => client.runCommand(
    containerId, ['rm', '-f', '--', '${joinPath(folder, partName(name))}.old', joinPath(folder, partName(name))],
    user: '0', timeout: const Duration(seconds: 10));

class FileProblem implements Exception {
  final String message;

  /// The part is the only copy, or one of two.
  final bool keepPart;
  const FileProblem(this.message, {this.keepPart = false});
  @override
  String toString() => message;
}
