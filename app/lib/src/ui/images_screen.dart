import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/models/docker_image.dart';
import '../state/providers.dart';
import 'image_detail_screen.dart';
import 'pull_sheet.dart';
import 'widgets/list_search.dart';
import 'widgets/resource_list.dart';
import 'widgets/resource_widgets.dart';
import 'widgets/write_gate.dart';

const _listKey = 'images';

class ImagesScreen extends ConsumerWidget {
  const ImagesScreen({super.key});

  static String? _tag(DockerImage img) =>
      img.repoTags.isNotEmpty && img.repoTags.first != '<none>:<none>' ? img.repoTags.first : null;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      appBar: SearchAppBar(
        title: 'Images',
        listKey: _listKey,
        actions: [
          WriteGate(child: IconButton(
            tooltip: 'Pull',
            icon: const Icon(Icons.download),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const PullSheet())),
          )),
          WriteGate(child: IconButton(
            tooltip: 'Prune',
            icon: const Icon(Icons.cleaning_services),
            onPressed: () => _prune(context, ref),
          )),
          IconButton(tooltip: 'Refresh', icon: const Icon(Icons.refresh), onPressed: () => refreshResources(ref, imagesProvider)),
        ],
      ),
      body: ResourceList(
        provider: imagesProvider,
        listKey: _listKey,
        empty: const EmptyState(icon: Icons.layers, title: 'No images', message: 'Pull an image to get started.'),
        // The untagged ones at the end.
        sortKey: (img) => _tag(img) ?? '\uffff${img.id}',
        texts: (img) => [...img.repoTags, img.id],
        used: (usage, img) => usage.image(img.id),
        row: (context, img, {required unused}) {
          final shortId = img.id.length > 19 ? img.id.substring(7, 19) : img.id;
          final name = _tag(img) ?? '<none> ($shortId)';
          return Card(
            child: ListTile(
              leading: const LeadingAvatar(icon: Icons.layers),
              title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Row(children: [
                Flexible(child: MonoText(shortId, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.bodySmall)),
                if (unused) const Padding(padding: EdgeInsets.only(left: 8), child: MetaChip('unused')),
              ]),
              trailing: MetaChip(formatImageSize(img.size)),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => ImageDetailScreen(imageId: img.id, title: name)),
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _prune(BuildContext context, WidgetRef ref) async {
    final messenger = ScaffoldMessenger.of(context);
    final danglingOnly = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Prune images'),
        content: const Text('Remove dangling images only, or all unused?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('All unused')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Dangling')),
        ],
      ),
    );
    if (danglingOnly == null) return;
    final client = ref.read(dockerClientProvider);
    if (client == null) return;
    try {
      HapticFeedback.mediumImpact();
      await client.pruneImages(danglingOnly: danglingOnly);
      ref.invalidate(imagesProvider);
      messenger.showSnackBar(const SnackBar(content: Text('Pruned')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Failed: $e')));
    }
  }
}
