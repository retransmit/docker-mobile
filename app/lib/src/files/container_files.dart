import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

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
    at = tidyPath(entry.target, from: parentOf(at));
  }
  throw const TarException('The links lead in a circle.');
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
    await entry.content.listen(null).cancel();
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

/// Puts the uploaded part in the place of [name]. Until then what was there
/// is untouched. A file that is mounted by itself cannot be replaced, only
/// written to.
const _placeScript = r'''
cd -- "$1" || exit 47
[ -d "$3" ] && { rm -f -- "$2"; exit 48; }
mv -f -- "$2" "$3" 2>/dev/null && exit 0
cat < "$2" > "$3" && rm -f -- "$2"
''';

Future<void> placeUpload(DockerApiClient client, String containerId, String folder, String name) async {
  final run = await client.runCommand(containerId, ['sh', '-c', _placeScript, 'sh', folder, './${partName(name)}', './$name'],
      user: '0', timeout: const Duration(minutes: 5));
  if (run.code == 48) throw const FileProblem('There is a folder of this name.');
  if (run.code != 0) {
    throw FileProblem('The container did not put the file in its place${run.err.isEmpty ? '.' : ': ${run.err}'}');
  }
}

/// Takes away what an upload left that did not get to its end.
Future<void> removePart(DockerApiClient client, String containerId, String folder, String name) => client.runCommand(
    containerId, ['rm', '-f', '--', joinPath(folder, partName(name))],
    user: '0', timeout: const Duration(seconds: 10));

class FileProblem implements Exception {
  final String message;
  const FileProblem(this.message);
  @override
  String toString() => message;
}
