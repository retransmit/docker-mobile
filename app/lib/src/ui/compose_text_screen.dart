import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/docker_error.dart';
import '../compose/compose_file.dart';
import '../compose/stack_plan.dart';
import '../compose/variables.dart';
import '../state/providers.dart';
import 'compose_review_screen.dart';
import 'route_is_open.dart';
import 'widgets/app_text_field.dart';

/// Takes the text of a Compose file and asks for what it leaves open. The
/// text can hold passwords: it stays in memory and goes nowhere but to Docker.
class ComposeTextScreen extends ConsumerStatefulWidget {
  const ComposeTextScreen({super.key});

  @override
  ConsumerState<ComposeTextScreen> createState() => _ComposeTextScreenState();
}

class _ComposeTextScreenState extends ConsumerState<ComposeTextScreen> {
  final _text = TextEditingController();
  final _textFocus = FocusNode();
  final _scroll = ScrollController();
  final _name = TextEditingController();
  final _folder = TextEditingController();
  final _dotEnv = TextEditingController();
  final _values = <String, TextEditingController>{};
  final _envFiles = <String, TextEditingController>{};
  Timer? _reading;

  /// What the text leaves open with everything filled in so far, and the
  /// variables that have a field, also once that is filled in.
  ComposeNeeds _needs = const ComposeNeeds();
  List<String> _asked = const [];
  List<String> _files = const [];
  List<Problem> _problems = const [];
  bool _looking = false;
  String _read = '';

  @override
  void initState() {
    super.initState();
    _text.addListener(_changed);
    _dotEnv.addListener(_changed);
  }

  @override
  void dispose() {
    _reading?.cancel();
    for (final c in [_text, _name, _folder, _dotEnv, ..._values.values, ..._envFiles.values]) {
      c.dispose();
    }
    _textFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  String get _all => [_text, _dotEnv, ..._values.values, ..._envFiles.values].map((c) => c.text).join('\u0000');

  void _changed() {
    if (_read == _all) return; // only the cursor moved
    _reading?.cancel();
    _reading = Timer(const Duration(milliseconds: 300), _ask);
    // The leave question depends on it.
    setState(() {});
  }

  /// The file with all that is filled in. A field left blank is empty only
  /// for the [last] reading; before that it is still open.
  ComposeFile _filled({bool last = false, bool named = false, List<String>? asked}) => readCompose(
        _text.text,
        name: named && _needs.name ? _name.text : null,
        folder: named ? _folder.text : null,
        variables: {
          ..._fromDotEnv(),
          for (final name in asked ?? _asked)
            if (last || _values[name]!.text.isNotEmpty) name: _values[name]!.text,
        },
        envFiles: {
          for (final MapEntry(key: path, value: box) in _envFiles.entries)
            if (box.text.trim().isNotEmpty) path: box.text,
        },
      );

  Map<String, String> _fromDotEnv() {
    try {
      return {
        for (final MapEntry(:key, :value) in parseEnvFile(_dotEnv.text).entries) key: ?value,
      };
    } on ComposeError {
      return const {};
    }
  }

  /// Finds out which fields to show.
  void _ask() {
    _reading?.cancel();
    if (!mounted) return;
    if (_text.text.trim().isEmpty) {
      return setState(() {
        _read = _all;
        _needs = const ComposeNeeds();
        _asked = const [];
        _files = const [];
      });
    }
    // Which fields there are does not depend on what is in them, but a value
    // can bring up a new one: a folder, the text of another file.
    final given = _fromDotEnv();
    final asked = <String>[], files = <String>[];
    ComposeNeeds needs;
    while (true) {
      needs = _filled(asked: asked).needs;
      final names = needs.variables.where((n) => !asked.contains(n) && !given.containsKey(n)).toList();
      if (names.isEmpty) break;
      for (final name in names) {
        _values[name] ??= TextEditingController()..addListener(_changed);
      }
      asked.addAll(names);
    }
    for (final path in readCompose(_text.text, variables: {...given, for (final n in asked) n: _values[n]!.text}).needs.envFiles) {
      _envFiles[path] ??= TextEditingController()..addListener(_changed);
      files.add(path);
    }
    setState(() {
      _read = _all;
      _needs = needs;
      _asked = asked;
      _files = files;
    });
  }

  Future<void> _check() async {
    if (_looking) return;
    FocusScope.of(context).unfocus();
    String fields() => '${_needs.name} ${_needs.folder} $_asked $_files ${_needs.usesVariables}';
    final before = fields();
    _ask();
    if (_text.text.trim().isEmpty) return _tell([const Problem(null, 'Paste the text of a Compose file first')]);
    if (_dotEnv.text.trim().isNotEmpty && _needs.usesVariables) {
      try {
        parseEnvFile(_dotEnv.text);
      } on ComposeError catch (e) {
        return _tell([Problem(null, 'In the text of the .env file, line ${e.line ?? 1}: ${e.text}')]);
      }
    }
    if (before != fields()) {
      // The fields have only just come up, and nobody has seen them.
      return _tell([const Problem(null, 'Look at the fields below the text first')]);
    }
    final file = _filled(last: true, named: true);
    final open = [
      if (file.needs.name) const Problem(null, 'Give the stack a name'),
      if (file.needs.folder) const Problem(null, 'Say which folder on the server ./ stands for'),
      for (final path in file.needs.envFiles) Problem(null, 'Paste the text of $path, or take it out of the file'),
    ];
    if (file.problems.isNotEmpty || open.isNotEmpty) return _tell([...open, ...file.problems]);

    final client = ref.read(dockerClientProvider);
    if (client == null) return;
    setState(() {
      _looking = true;
      _problems = const [];
    });
    try {
      final (containers, images) = (client.listContainers(), client.listImages());
      final (networks, volumes) = (client.listNetworks(), client.listVolumes());
      await Future.wait([containers, images, networks, volumes]);
      final look = ServerLook(containers: await containers, images: await images, networks: await networks, volumes: await volumes);
      if (!mounted || !routeIsOpen(context)) return;
      final plan = planStack(file, look);
      final finished = await Navigator.of(context)
          .push<bool>(MaterialPageRoute(builder: (_) => ComposeReviewScreen(plan: plan, text: _text.text)));
      if ((finished ?? false) && mounted) closeRoute(context);
    } on DockerError catch (e) {
      if (mounted) _tell([Problem(null, '$e')]);
    } finally {
      if (mounted) setState(() => _looking = false);
    }
  }

  void _tell(List<Problem> problems) {
    setState(() => _problems = problems);
    if (_scroll.hasClients) unawaited(_scroll.animateTo(0, duration: const Duration(milliseconds: 200), curve: Curves.easeOut));
  }

  /// Marks a line in the text and brings it into view.
  void _showLine(int line) {
    final lines = _text.text.split('\n');
    final start = lines.take(line - 1).fold(0, (sum, l) => sum + l.length + 1).clamp(0, _text.text.length);
    _textFocus.requestFocus();
    _text.selection = TextSelection(
        baseOffset: start, extentOffset: (start + (line <= lines.length ? lines[line - 1].length : 0)).clamp(0, _text.text.length));
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    if (data?.text?.isNotEmpty ?? false) {
      if (_text.text.trim().isNotEmpty) {
        final replace = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Replace the text?'),
            content: const Text('What you copied takes the place of the whole Compose file here.'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
              TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Replace')),
            ],
          ),
        );
        if (replace != true || !mounted) return;
      }
      _text.text = data!.text!.replaceAll('\r\n', '\n');
      _problems = const [];
      _ask();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('There is no text to paste')));
    }
  }

  Future<void> _askToLeave() async {
    final leave = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Discard the text?'),
        content: const Text('It is not saved anywhere by this app.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Stay')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Discard')),
        ],
      ),
    );
    if (leave == true && mounted) Navigator.of(context).pop();
  }

  Widget _box(TextEditingController controller, String label, {int minLines = 3, int maxLines = 8, String? hint, FocusNode? focus}) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: TextField(
          controller: controller,
          focusNode: focus,
          minLines: minLines,
          maxLines: maxLines,
          keyboardType: TextInputType.multiline,
          // The keyboard must neither change it nor learn from it.
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          smartDashesType: SmartDashesType.disabled,
          smartQuotesType: SmartQuotesType.disabled,
          style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
          decoration: InputDecoration(labelText: label, hintText: hint, alignLabelWithHint: true),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget heading(String text) => Padding(
          padding: const EdgeInsets.only(top: 8, bottom: 8),
          child: Text(text, style: theme.textTheme.titleMedium),
        );
    return PopScope(
      canPop: _text.text.trim().isEmpty,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _askToLeave();
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('From a Compose file'),
          actions: [IconButton(tooltip: 'Paste', icon: const Icon(Icons.content_paste), onPressed: _paste)],
        ),
        body: ListView(
          controller: _scroll,
          padding: const EdgeInsets.all(16),
          children: [
            if (_problems.isNotEmpty)
              ProblemList(_problems, onLine: _showLine),
            _box(_text, 'Compose file', minLines: 10, maxLines: 18, hint: 'services:\n  web:\n    image: nginx', focus: _textFocus),
            if (_needs.name) ...[
              heading('Name of the stack'),
              AppTextField(controller: _name, label: 'Name, such as myapp', icon: Icons.label_outline, last: true),
            ],
            if (_needs.folder) ...[
              heading('Folder on the server'),
              Text('The file has paths that start with a dot. They are inside of this folder.', style: theme.textTheme.bodySmall),
              const SizedBox(height: 8),
              AppTextField(controller: _folder, label: 'Folder, such as /home/me/myapp', icon: Icons.folder_outlined, last: true),
            ],
            if (_needs.usesVariables) ...[
              heading('Variables'),
              _box(_dotEnv, 'Text of the .env file, if there is one'),
              if (_asked.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text('Every variable has a value or a default.', style: theme.textTheme.bodySmall),
                ),
              if (_asked.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text('These have no default. What you leave blank is empty.', style: theme.textTheme.bodySmall),
                ),
              for (final name in _asked)
                AppTextField(
                  key: ValueKey('variable $name'),
                  controller: _values[name]!,
                  label: name,
                  icon: Icons.data_object,
                  obscure: RegExp('pass|secret|token|key|pwd', caseSensitive: false).hasMatch(name),
                  last: true,
                ),
            ],
            for (final path in _files) ...[
              heading('Text of $path'),
              KeyedSubtree(key: ValueKey('env file $path'), child: _box(_envFiles[path]!, 'The app cannot read it from the server')),
            ],
          ],
        ),
        bottomNavigationBar: SafeArea(
          child: Padding(
            // Above the keyboard too.
            padding: EdgeInsets.fromLTRB(16, 8, 16, 16 + MediaQuery.viewInsetsOf(context).bottom),
            child: FilledButton(
              onPressed: _looking ? null : _check,
              child: Text(_looking ? 'Looking at the server...' : 'Check'),
            ),
          ),
        ),
      ),
    );
  }
}
