import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../lock/app_lock.dart';
import '../lock/lock_cover.dart';
import '../state/theme_provider.dart';

class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  static const List<int> _swatches = [0xFF2496ED, 0xFF14B8A6, 0xFF6366F1, 0xFF22C55E, 0xFFF97316, 0xFFEC4899];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(themeSettingsProvider);
    final n = ref.read(themeSettingsProvider.notifier);
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('Theme', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          SegmentedButton<ThemeMode>(
            segments: const [
              ButtonSegment(value: ThemeMode.system, label: Text('System'), icon: Icon(Icons.brightness_auto)),
              ButtonSegment(value: ThemeMode.light, label: Text('Light'), icon: Icon(Icons.light_mode)),
              ButtonSegment(value: ThemeMode.dark, label: Text('Dark'), icon: Icon(Icons.dark_mode)),
            ],
            selected: {s.mode},
            onSelectionChanged: (v) => n.setMode(v.first),
          ),
          const SizedBox(height: 16),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Dynamic colors'),
            subtitle: const Text('Use wallpaper colors (Android 12+)'),
            value: s.useDynamicColor,
            onChanged: n.setDynamic,
          ),
          const SizedBox(height: 8),
          Opacity(
            opacity: s.useDynamicColor ? 0.5 : 1.0,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Accent (used when dynamic colors are off)'),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    for (final c in _swatches)
                      GestureDetector(
                        key: ValueKey('accent-0x${c.toRadixString(16).toUpperCase().padLeft(8, '0')}'),
                        onTap: () => n.setSeed(c),
                        child: Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: Color(c),
                            shape: BoxShape.circle,
                            border: s.seed == c ? Border.all(width: 3, color: scheme.onSurface) : null,
                          ),
                          child: s.seed == c ? const Icon(Icons.check, color: Colors.white, size: 20) : null,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          const Divider(height: 40),
          const _LockSetting(),
        ],
      ),
    );
  }
}

class _LockSetting extends ConsumerWidget {
  const _LockSetting();

  static const _delays = {0: 'At once', 1: 'After 1 minute', 5: 'After 5 minutes', 15: 'After 15 minutes'};

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lock = ref.watch(appLockProvider);
    final notifier = ref.read(appLockProvider.notifier);
    final theme = Theme.of(context);
    final noShots = lock.settings.on && (ref.watch(screenshotsBlockedProvider).valueOrNull ?? false);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('App lock', style: TextStyle(fontWeight: FontWeight.bold)),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Lock the app'),
          subtitle: const Text('Asks for your fingerprint, your face or the PIN of this phone. '
              'It does not help against someone who knows that PIN.'),
          value: lock.settings.on,
          onChanged: lock.asking ? null : (on) => on ? notifier.turnOn() : notifier.turnOff(),
        ),
        if (lock.message != null)
          Semantics(
            liveRegion: true,
            child: Text(lock.message!, style: TextStyle(color: theme.colorScheme.error)),
          ),
        if (lock.settings.on) ...[
          const SizedBox(height: 8),
          DropdownButtonFormField<int>(
            initialValue: _delays.containsKey(lock.settings.after.inMinutes) ? lock.settings.after.inMinutes : 1,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Lock when the app was left'),
            items: [for (final MapEntry(:key, :value) in _delays.entries) DropdownMenuItem(value: key, child: Text(value))],
            onChanged: (minutes) => notifier.setDelay(Duration(minutes: minutes!)),
          ),
          const SizedBox(height: 8),
          Text(
            'It also locks at every fresh start. In the recent apps nothing of it is shown'
            '${noShots ? ', and on this version of Android screenshots of it are not possible' : ''}.',
            style: theme.textTheme.bodySmall,
          ),
        ],
      ],
    );
  }
}
