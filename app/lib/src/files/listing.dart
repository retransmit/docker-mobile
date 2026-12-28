import 'dart:convert';
import 'dart:typed_data';

import '../api/models/container_detail.dart' show MountInfo;

enum FileKind { folder, file, link, other }

class FileEntry {
  final String name;

  /// Of a link, that of what it leads to; [FileKind.link] when that is nothing.
  final FileKind kind;

  /// Null when the container cannot tell.
  final int? size;
  final DateTime? changed;

  /// Null when the container cannot tell.
  final int? mode, uid, gid;

  /// Where a link leads, as it is written in it.
  final String? target;

  /// Its name is not text as the app knows it, so it cannot be asked for.
  final bool unreadableName;
  const FileEntry({
    required this.name,
    required this.kind,
    this.size,
    this.changed,
    this.mode,
    this.uid,
    this.gid,
    this.target,
    this.unreadableName = false,
  });
}

class Folder {
  final List<FileEntry> entries;

  /// There are more than [kMostEntries].
  final bool more;
  const Folder(this.entries, {this.more = false});
}

enum FolderProblem { notFound, notAFolder, notAllowed, noShell }

class FolderException implements Exception {
  final FolderProblem problem;
  const FolderException(this.problem);
  @override
  String toString() => switch (problem) {
        FolderProblem.notFound => 'There is nothing at this path.',
        FolderProblem.notAFolder => 'This is not a folder.',
        FolderProblem.notAllowed => 'The container does not let anyone in here.',
        FolderProblem.noShell => 'This container has no shell, so its folders cannot be shown. '
            'If you know the path of a file, type it above.',
      };
}

const kMostEntries = 2000;

/// Writes "DM1 COUNT MORE", the names each with a zero byte, a line about
/// each, and then where the links lead. The folder is an argument, never a
/// part of the script. `$2` is empty when `stat` is to be left out.
const _script = r'''
CDPATH=
[ -e "$1" ] || [ -L "$1" ] || exit 45
[ -d "$1" ] || exit 46
cd -- "$1" || exit 47
s=$2 m=0 n=0
set -- .[!.]* ..?* *
for f do
  shift
  if [ -e "$f" ] || [ -L "$f" ]; then
    if [ $n -ge 2000 ]; then m=1; continue; fi
    n=$((n+1))
    set -- "$@" "$f"
  fi
done
printf 'DM1 %s %s\n' $n $m
[ $n -gt 0 ] || exit 0
printf '%s\0' "$@"
if [ -n "$s" ]; then stat -c '%f %s %Y %u %g' -- "$@"; else
  for f do
    if [ -L "$f" ]; then echo a000; elif [ -d "$f" ]; then echo 4000; elif [ -f "$f" ]; then echo 8000; else echo 0; fi
  done
fi
echo LINKS
for f do
  if [ -L "$f" ]; then
    printf '%s\0' "$f"
    readlink "./$f"
    printf '\0'
    if [ -d "$f" ]; then echo 4000; elif [ -f "$f" ]; then echo 8000; elif [ -e "$f" ]; then echo 0; else echo a000; fi
  fi
done
''';

/// What to run in the container. Without [details] it needs nothing but a shell.
List<String> listCommand(String path, {bool details = true}) => ['sh', '-c', _script, 'sh', path, details ? 'stat' : ''];

/// Reads what [listCommand] wrote. Null when `stat` did not say something
/// about every entry; then it has to be asked again without.
Folder? parseListing(List<int> out) {
  final bytes = out is Uint8List ? out : Uint8List.fromList(out);
  var at = 0;
  Uint8List until(int stop) {
    final end = bytes.indexOf(stop, at);
    if (end < 0) throw const FormatException('The list of the folder ended too early.');
    final part = Uint8List.sublistView(bytes, at, end);
    at = end + 1;
    return part;
  }

  final head = latin1.decode(until(10)).split(' ');
  final count = head.length == 3 && head[0] == 'DM1' ? int.tryParse(head[1]) : null;
  if (count == null || count > kMostEntries) throw const FormatException('The container answered with something else than a list.');
  if (count == 0) return const Folder([]);
  final names = [for (var i = 0; i < count; i++) until(0)];
  final facts = <List<int?>>[];
  while (true) {
    final line = latin1.decode(until(10));
    if (line == 'LINKS') break;
    final parts = line.split(' ');
    facts.add([int.tryParse(parts.first, radix: 16), for (final p in parts.skip(1)) int.tryParse(p)]);
  }
  if (facts.length != count) return null;
  final links = <String, (String, FileKind)>{};
  while (at < bytes.length) {
    final name = latin1.decode(until(0));
    final target = until(0);
    // readlink ends its answer with a line break.
    final text = target.isNotEmpty && target.last == 10 ? Uint8List.sublistView(target, 0, target.length - 1) : target;
    links[name] = (utf8.decode(text, allowMalformed: true), _kind(int.tryParse(latin1.decode(until(10)), radix: 16)));
  }
  final entries = <FileEntry>[];
  for (var i = 0; i < count; i++) {
    final f = facts[i];
    final link = links[latin1.decode(names[i])];
    String? name;
    try {
      name = utf8.decode(names[i]);
    } on FormatException {
      // shown, but nothing can be done with it
    }
    entries.add(FileEntry(
      name: name ?? utf8.decode(names[i], allowMalformed: true),
      unreadableName: name == null,
      kind: link?.$2 ?? _kind(f[0]),
      size: f.length > 1 && link == null ? f[1] : null,
      changed: f.length > 2 && f[2] != null ? DateTime.fromMillisecondsSinceEpoch(f[2]! * 1000) : null,
      mode: f.length > 4 && f[0] != null ? f[0]! & 0xfff : null,
      uid: f.length > 4 ? f[3] : null,
      gid: f.length > 4 ? f[4] : null,
      target: link?.$1,
    ));
  }
  int rank(FileEntry e) => e.kind == FileKind.folder ? 0 : 1;
  entries.sort((a, b) {
    final kinds = rank(a).compareTo(rank(b));
    if (kinds != 0) return kinds;
    final names = a.name.toLowerCase().compareTo(b.name.toLowerCase());
    return names != 0 ? names : a.name.compareTo(b.name);
  });
  return Folder(entries, more: head[2] == '1');
}

FileKind _kind(int? mode) => switch ((mode ?? 0) & 0xf000) {
      0x4000 => FileKind.folder,
      0x8000 => FileKind.file,
      0xa000 => FileKind.link,
      _ => FileKind.other,
    };

/// `/a/./b/../c` as `/a/c`; what does not start with / is taken from [from].
String tidyPath(String path, {String from = '/'}) {
  final parts = <String>[];
  for (final part in (path.startsWith('/') ? path : '$from/$path').split('/')) {
    if (part == '..') {
      if (parts.isNotEmpty) parts.removeLast();
    } else if (part.isNotEmpty && part != '.') {
      parts.add(part);
    }
  }
  return '/${parts.join('/')}';
}

String joinPath(String folder, String name) => folder == '/' ? '/$name' : '$folder/$name';
String parentOf(String path) => tidyPath('$path/..');
String nameOf(String path) => path == '/' ? '/' : path.split('/').last;

/// What [path] is on; null for the container itself, which goes when the
/// container is replaced.
MountInfo? mountOf(String path, List<MountInfo> mounts) {
  MountInfo? best;
  for (final m in mounts) {
    final at = tidyPath(m.destination);
    if ((at == '/' || path == at || path.startsWith('$at/')) && at.length > (best == null ? 0 : tidyPath(best.destination).length)) best = m;
  }
  return best;
}

/// Docker's archives come from the disk of the container and do not see what
/// is only there while it runs. Why [path] cannot be read or written that
/// way, or null.
String? whyNotArchive(String path, List<MountInfo> mounts) {
  final live = mountOf(path, mounts)?.type == 'tmpfs' ||
      const ['/proc', '/sys', '/dev'].any((at) => path == at || path.startsWith('$at/')) && mountOf(path, mounts) == null;
  return live ? 'This is only in the memory of the running container. Docker cannot copy files there or from there.' : null;
}
