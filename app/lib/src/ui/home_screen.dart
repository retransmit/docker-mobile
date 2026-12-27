import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/providers.dart';
import 'containers_screen.dart';
import 'images_screen.dart';
import 'networks_screen.dart';
import 'system_screen.dart';
import 'volumes_screen.dart';

class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen> {
  int _index = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _showWarning());
  }

  void _showWarning() {
    if (!mounted) return;
    final warning = ref.read(sessionProvider).warning;
    if (warning == null) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(warning)));
    ref.read(sessionProvider.notifier).acknowledgeWarning();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _index,
        children: [
          // The container list is read again every minute, only while it shows.
          ContainersScreen(active: _index == 0),
          const ImagesScreen(),
          const NetworksScreen(),
          const VolumesScreen(),
          // Every tab stays mounted. The dashboard's disk-usage call can take
          // minutes, so that one is fetched only while its tab shows.
          SystemScreen(active: _index == 4),
        ],
      ),
      bottomNavigationBar: Column(mainAxisSize: MainAxisSize.min, children: [
        if (ref.watch(readOnlyProvider))
          Material(
            color: Theme.of(context).colorScheme.secondaryContainer,
            child: const Padding(
              padding: EdgeInsets.symmetric(vertical: 4),
              child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                Icon(Icons.visibility, size: 16),
                SizedBox(width: 8),
                Text('Read-only'),
              ]),
            ),
          ),
        NavigationBar(
        selectedIndex: _index,
        onDestinationSelected: (i) { HapticFeedback.selectionClick(); setState(() => _index = i); },
        destinations: const [
          NavigationDestination(icon: Icon(Icons.inventory), label: 'Containers'),
          NavigationDestination(icon: Icon(Icons.layers), label: 'Images'),
          NavigationDestination(icon: Icon(Icons.hub), label: 'Networks'),
          NavigationDestination(icon: Icon(Icons.storage), label: 'Volumes'),
          NavigationDestination(icon: Icon(Icons.monitor_heart), label: 'System'),
        ],
        ),
      ]),
    );
  }
}
