import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/models/container_detail.dart';
import '../files/container_files.dart' show readFolder;
import '../files/listing.dart';
import '../state/providers.dart';
import '../state/transfer_notifier.dart';
import 'file_view_screen.dart';
import 'route_is_open.dart';
import 'widgets/error_view.dart';
import 'widgets/resource_widgets.dart';
import 'widgets/skeletons.dart';
import 'widgets/transfer_bar.dart';

/// The folders of a container: looking into files, getting them out and in.
class FilesScreen extends ConsumerStatefulWidget {
  final String containerId, containerName;
  const FilesScreen({super.key, required this.containerId, required this.containerName});

  @override
  ConsumerState<FilesScreen> createState() => _FilesScreenState();
}

class _FilesScreenState extends ConsumerState<FilesScreen> {
  /// The folders on the way here; the last one is shown.
  List<String> _way = const [];
  final _typed = TextEditingController();

  @override
  void dispose() {
    _typed.dispose();
    super.dispose();
  }

  void _go(String path) {
    if (_way.isNotEmpty && _way.last == path) return ref.invalidate(folderProvider((widget.containerId, path)));
    setState(() {
      _way = [..._way, path];
      _typed.text = path;
    });
  }

  void _back() => setState(() {
        _way = _way.sublist(0, _way.length - 1);
        _typed.text = _way.last;
      });

  void _view(String path) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => FileViewScreen(containerId: widget.containerId, path: path)));

  void _download(String path, {bool folder = false}) =>
      ref.read(transferProvider.notifier).download(widget.containerId, path, folder: folder);

  void _tell(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  bool get _free {
    if (ref.read(transferProvider)?.phase != TransferPhase.running) return true;
    _tell('One download or upload at a time.');
    return false;
  }

  /// What can be done with a path, from below.
  Future<void> _open(String path, {FileEntry? entry}) async {
    final folder = entry?.kind == FileKind.folder;
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheet) => SafeArea(
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(nameOf(path), style: Theme.of(sheet).textTheme.titleLarge),
                MonoText(path, style: Theme.of(sheet).textTheme.bodySmall),
                if (entry != null)
                  Text(
                    [
                      if (entry.target != null) 'Leads to ${entry.target}',
                      if (entry.size != null && !folder) '${entry.size} bytes',
                      if (entry.mode != null && entry.target == null) 'Owner ${entry.uid}:${entry.gid}, mode ${entry.mode!.toRadixString(8)}',
                    ].join('\n'),
                    style: Theme.of(sheet).textTheme.bodySmall,
                  ),
              ]),
            ),
            if (!folder) ListTile(leading: const Icon(Icons.article_outlined), title: const Text('View'), onTap: () => Navigator.pop(sheet, 'view')),
            ListTile(
              leading: const Icon(Icons.download),
              title: Text(folder ? 'Download as an archive (.tar)' : 'Download'),
              onTap: () => Navigator.pop(sheet, 'download'),
            ),
          ]),
        ),
      ),
    );
    if (!mounted) return;
    if (choice == null) return;
    final why = whyNotArchive(path, ref.read(containerDetailProvider(widget.containerId)).valueOrNull?.mounts ?? const []);
    if (why != null) return _tell(why);
    if (choice == 'view') _view(path);
    if (choice == 'download' && _free) _download(path, folder: folder);
  }

  void _tap(String folder, FileEntry e) {
    if (e.unreadableName) return _tell('The name of this one is not readable text, so it cannot be opened here.');
    final path = joinPath(folder, e.name);
    switch (e.kind) {
      case FileKind.folder:
        _go(path);
      case FileKind.file:
        _open(path, entry: e);
      case FileKind.link:
        _tell('This link leads to nothing: ${e.target ?? ''}');
      case FileKind.other:
        _tell('This is not a file but a device, a pipe or a socket.');
    }
  }

  Future<bool> _agree(String title, String text, String yes) async =>
      await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: SingleChildScrollView(child: Text(text)),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: Text(yes)),
          ],
        ),
      ) ??
      false;

  Future<void> _upload(String folder, List<MountInfo> mounts) async {
    if (!_free) return;
    final on = mountOf(folder, mounts);
    if (on != null && !on.rw) return _tell('This folder is mounted read-only in the container.');
    final live = whyNotArchive(folder, mounts);
    if (live != null) return _tell(live);
    final notifier = ref.read(transferProvider.notifier);
    final files = await notifier.choose();
    final client = ref.read(dockerClientProvider);
    if (files.isEmpty || client == null || !mounted) return;
    for (final f in files) {
      final why = whyNotName(f.name);
      if (why != null) return _tell('${f.name}: $why');
    }
    if ({for (final f in files) f.name}.length != files.length) return _tell('Two of these files have the same name.');
    // What was on the screen can be old.
    final Folder now;
    try {
      now = await readFolder(client, widget.containerId, folder);
    } catch (e) {
      if (mounted) _tell('$e');
      return;
    }
    if (!mounted || !routeIsOpen(context)) return;
    final there = {for (final e in now.entries) e.name: e};
    final replaced = <String, FileEntry>{};
    for (final f in files) {
      final e = there[f.name];
      if (e == null) continue;
      if (e.target != null) return _tell('${f.name} is a link in the container. Upload into the folder it leads to.');
      if (e.kind == FileKind.folder) return _tell('There is a folder called ${f.name} already.');
      if (e.kind != FileKind.file) return _tell('${f.name} is not a file in the container.');
      replaced[f.name] = e;
    }
    if (now.more && !await _agree('Upload here?', 'This folder has more files than the app can look at. A file of the same name would be replaced.', 'Upload')) return;
    if (!mounted) return;
    if (replaced.isNotEmpty &&
        !await _agree('Replace ${replaced.length == 1 ? replaced.keys.single : '${replaced.length} files'}?',
            '${replaced.length == 1 ? 'It is' : 'They are'} in the container already, and what is in ${replaced.length == 1 ? 'it' : 'them'} will be gone:\n\n${replaced.keys.join('\n')}', 'Replace')) {
      return;
    }
    if (!mounted) return;
    await notifier.upload(widget.containerId, folder, files, replaced: replaced);
    if (mounted) ref.invalidate(folderProvider((widget.containerId, folder)));
  }

  @override
  Widget build(BuildContext context) {
    final detail = ref.watch(containerDetailProvider(widget.containerId));
    final c = detail.valueOrNull;
    if (c != null && _way.isEmpty) {
      _way = [tidyPath(c.workingDir)];
      _typed.text = _way.last;
    }
    final running = c?.state.running ?? false;
    final path = _way.isEmpty ? '/' : _way.last;
    final listed = c != null && running && !c.state.paused ? ref.watch(folderProvider((widget.containerId, path))) : null;
    return PopScope(
      canPop: _way.length < 2,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _back();
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Files'),
          leading: BackButton(onPressed: () => Navigator.of(context).pop()),
          actions: [
            IconButton(
              tooltip: 'Up',
              icon: const Icon(Icons.arrow_upward),
              onPressed: path == '/' ? null : () => _go(parentOf(path)),
            ),
            IconButton(
              tooltip: 'Refresh',
              icon: const Icon(Icons.refresh),
              onPressed: () {
                ref.invalidate(containerDetailProvider(widget.containerId));
                ref.invalidate(folderProvider((widget.containerId, path)));
              },
            ),
            IconButton(
              tooltip: 'Download this folder',
              icon: const Icon(Icons.download),
              onPressed: c == null
                  ? null
                  : () {
                      final why = whyNotArchive(path, c.mounts);
                      if (why != null) return _tell(why);
                      if (_free) _download(path, folder: true);
                    },
            ),
          ],
        ),
        floatingActionButton: listed?.valueOrNull == null
            ? null
            : FloatingActionButton(tooltip: 'Upload here', onPressed: () => _upload(path, c!.mounts), child: const Icon(Icons.upload)),
        bottomNavigationBar: const TransferBar(),
        body: c == null
            ? detail.hasError
                ? ErrorView(error: detail.error!, onRetry: () => ref.invalidate(containerDetailProvider(widget.containerId)), busy: detail.isRefreshing)
                : const SkeletonList()
            : Column(children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: TextField(
                    controller: _typed,
                    autocorrect: false,
                    enableSuggestions: false,
                    textInputAction: TextInputAction.go,
                    onSubmitted: (text) => listed == null || listed.error is FolderException && (listed.error! as FolderException).problem == FolderProblem.noShell
                        ? _open(tidyPath(text.trim()))
                        : _go(tidyPath(text.trim())),
                    style: const TextStyle(fontFamily: 'monospace'),
                    decoration: const InputDecoration(labelText: 'Path', prefixIcon: Icon(Icons.folder_open)),
                  ),
                ),
                _Stays(path: path, mounts: c.mounts),
                Expanded(
                  child: listed == null
                      ? _Note(c.state.paused
                          ? 'The container is paused, so its folders cannot be shown.'
                          : 'The container is not running, so its folders cannot be shown. If you know the path of a file, type it above.')
                      : listed.when(
                          skipLoadingOnRefresh: true,
                          loading: () => const SkeletonList(),
                          error: (e, _) => switch (e) {
                            FolderException(problem: FolderProblem.notAFolder) => _NoFolder(path: path, onOpen: () => _open(path)),
                            FolderException() => _Note('$e'),
                            _ => ErrorView(error: e, onRetry: () => ref.invalidate(folderProvider((widget.containerId, path))), busy: listed.isRefreshing),
                          },
                          data: (folder) => folder.entries.isEmpty
                              ? const _Note('This folder is empty.')
                              : ListView.builder(
                                  padding: const EdgeInsets.only(bottom: 88),
                                  itemCount: folder.entries.length + (folder.more ? 1 : 0),
                                  itemBuilder: (context, i) => i == folder.entries.length
                                      ? const Padding(padding: EdgeInsets.all(16), child: Text('Only the first $kMostEntries are shown.'))
                                      : _EntryTile(folder.entries[i],
                                          onTap: () => _tap(path, folder.entries[i]),
                                          onLongPress: folder.entries[i].unreadableName || !const {FileKind.folder, FileKind.file}.contains(folder.entries[i].kind)
                                              ? null
                                              : () => _open(joinPath(path, folder.entries[i].name), entry: folder.entries[i])),
                                ),
                        ),
                ),
              ]),
      ),
    );
  }
}

class _EntryTile extends StatelessWidget {
  final FileEntry e;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  const _EntryTile(this.e, {required this.onTap, this.onLongPress});

  static String _date(DateTime d) {
    String two(int n) => '$n'.padLeft(2, '0');
    final l = d.toLocal();
    return '${l.year}-${two(l.month)}-${two(l.day)} ${two(l.hour)}:${two(l.minute)}';
  }

  @override
  Widget build(BuildContext context) => ListTile(
        leading: Icon(switch (e.kind) {
          FileKind.folder => Icons.folder,
          FileKind.file => Icons.insert_drive_file_outlined,
          FileKind.link => Icons.link_off,
          FileKind.other => Icons.settings_input_component,
        }),
        title: Text(e.name.replaceAll('\n', '\u23ce'), maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: Text([
          if (e.target != null) 'leads to ${e.target}',
          if (e.kind == FileKind.file && e.size != null) e.size! < 1024 ? '${e.size} bytes' : e.size! < 1024 * 1024 ? '${(e.size! / 1024).toStringAsFixed(1)} KB' : formatImageSize(e.size!),
          if (e.changed != null) _date(e.changed!),
        ].join('  '), maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: e.kind == FileKind.folder ? const Icon(Icons.chevron_right) : null,
        onTap: onTap,
        onLongPress: onLongPress,
      );
}

/// Whether what is here outlives the container.
class _Stays extends StatelessWidget {
  final String path;
  final List<MountInfo> mounts;
  const _Stays({required this.path, required this.mounts});

  @override
  Widget build(BuildContext context) {
    final on = mountOf(path, mounts);
    final (icon, text) = switch (on?.type) {
      null => (Icons.hourglass_bottom, 'Part of the container: gone when it is updated or made anew.'),
      'tmpfs' => (Icons.hourglass_bottom, 'In memory only: gone when the container stops.'),
      'bind' => (Icons.save_outlined, 'Stays: this is ${on!.source} on the server.'),
      _ => (Icons.save_outlined, 'Stays: this is in a volume.'),
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Row(children: [
        Icon(icon, size: 16),
        const SizedBox(width: 8),
        Expanded(child: Text('$text${on != null && !on.rw ? ' Read-only.' : ''}', style: Theme.of(context).textTheme.bodySmall)),
      ]),
    );
  }
}

class _Note extends StatelessWidget {
  final String text;
  const _Note(this.text);

  @override
  Widget build(BuildContext context) =>
      Center(child: SingleChildScrollView(padding: const EdgeInsets.all(24), child: Text(text, textAlign: TextAlign.center)));
}

/// The path that was typed is a file.
class _NoFolder extends StatelessWidget {
  final String path;
  final VoidCallback onOpen;
  const _NoFolder({required this.path, required this.onOpen});

  @override
  Widget build(BuildContext context) => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text('${nameOf(path)} is not a folder.', textAlign: TextAlign.center),
          TextButton(onPressed: onOpen, child: const Text('Open the file')),
        ]),
      );
}
