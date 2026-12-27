import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../storage/settings_store.dart';
import 'theme_provider.dart';

/// Whether long log lines wrap. The choice is kept on the phone.
class LogWrapNotifier extends StateNotifier<bool> {
  final SettingsStore _store;
  bool _chosen = false;
  LogWrapNotifier(this._store) : super(true) {
    _load();
  }

  Future<void> _load() async {
    try {
      final wrap = await _store.loadLogWrap();
      if (mounted && !_chosen) state = wrap;
    } catch (_) {}
  }

  void toggle() {
    _chosen = true;
    state = !state;
    // The view has changed already: a choice that cannot be kept is no error.
    _store.saveLogWrap(state).catchError((Object _) {});
  }
}

final logWrapProvider =
    StateNotifierProvider<LogWrapNotifier, bool>((ref) => LogWrapNotifier(ref.watch(settingsStoreProvider)));
