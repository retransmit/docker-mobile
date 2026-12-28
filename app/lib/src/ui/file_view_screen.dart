import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/docker_error.dart';
import '../files/container_files.dart';
import '../files/listing.dart';
import '../state/providers.dart';

/// Shows a small text file of a container.
class FileViewScreen extends ConsumerStatefulWidget {
  final String containerId, path;
  const FileViewScreen({super.key, required this.containerId, required this.path});

  @override
  ConsumerState<FileViewScreen> createState() => _FileViewScreenState();
}

class _FileViewScreenState extends ConsumerState<FileViewScreen> {
  late Future<FileText> _text = _read();
  bool _wrap = true;

  Future<FileText> _read() {
    final client = ref.read(dockerClientProvider);
    if (client == null) return Future.error(const DockerError(DockerErrorKind.unknown, 'Not connected'));
    return readText(client, widget.containerId, widget.path).timeout(const Duration(minutes: 1));
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
        future: _text,
        builder: (context, answer) {
          final text = switch (answer.data) { ShownText(:final text) => text, _ => null };
          final style = Theme.of(context).textTheme.bodySmall?.copyWith(fontFamily: 'monospace');
          return Scaffold(
            appBar: AppBar(
              title: Text(nameOf(widget.path)),
              actions: [
                if (text != null) ...[
                  IconButton(
                    tooltip: _wrap ? 'Do not wrap lines' : 'Wrap lines',
                    icon: const Icon(Icons.wrap_text),
                    isSelected: _wrap,
                    onPressed: () => setState(() => _wrap = !_wrap),
                  ),
                  IconButton(
                    tooltip: 'Copy all',
                    icon: const Icon(Icons.copy),
                    onPressed: () {
                      unawaited(Clipboard.setData(ClipboardData(text: text)));
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Copied')));
                    },
                  ),
                ],
              ],
            ),
            body: answer.connectionState != ConnectionState.done
                ? const Center(child: CircularProgressIndicator())
                : text == null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(mainAxisSize: MainAxisSize.min, children: [
                            Text(switch (answer.data) { NotShown(:final why) => why, _ => '${answer.error}' }, textAlign: TextAlign.center),
                            if (answer.hasError)
                              TextButton(onPressed: () => setState(() => _text = _read()), child: const Text('Try again')),
                          ]),
                        ),
                      )
                    : text.isEmpty
                        ? const Center(child: Text('The file is empty.'))
                        : _Lines(text: text, wrap: _wrap, style: style),
          );
        },
      );
}

class _Lines extends StatelessWidget {
  final String text;
  final bool wrap;
  final TextStyle? style;
  const _Lines({required this.text, required this.wrap, required this.style});

  @override
  Widget build(BuildContext context) {
    final body = Padding(padding: const EdgeInsets.all(16), child: SelectableText(text, style: style));
    return Scrollbar(
      child: SingleChildScrollView(
        primary: true,
        child: wrap ? SizedBox(width: double.infinity, child: body) : SingleChildScrollView(scrollDirection: Axis.horizontal, child: body),
      ),
    );
  }
}
