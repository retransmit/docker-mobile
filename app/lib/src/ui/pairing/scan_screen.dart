import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../pairing/pairing_link.dart';
import '../route_is_open.dart';

/// Builds the camera view; it hands over the text of every QR code it sees
/// (overridden with a fake in tests).
final scannerProvider = Provider<Widget Function(void Function(String text) onText)>((ref) => _CameraScanner.new);

/// Counts the screens on which the user is pairing. While there is one, a
/// link from outside must not put another over it: the tap meant for the
/// first would go to the second.
class PairingInProgress {
  int screens = 0;
}

final pairingInProgressProvider = Provider<PairingInProgress>((ref) => PairingInProgress());

/// Scans the QR code that `docker-mobile-agent pair` shows and returns its
/// [PairingLink].
class ScanScreen extends ConsumerStatefulWidget {
  const ScanScreen({super.key});

  @override
  ConsumerState<ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends ConsumerState<ScanScreen> {
  String? _problem;
  bool _done = false;
  late final PairingInProgress _inProgress = ref.read(pairingInProgressProvider);

  @override
  void initState() {
    super.initState();
    _inProgress.screens++;
  }

  @override
  void dispose() {
    _inProgress.screens--;
    super.dispose();
  }

  void _onText(String text) {
    if (_done || !mounted) return;
    if (!PairingLink.looksLikeOne(text)) {
      setState(() => _problem = 'This QR code is not from a docker-mobile agent');
      return;
    }
    final PairingLink link;
    try {
      link = PairingLink.parse(text);
    } on FormatException catch (e) {
      setState(() => _problem = e.message);
      return;
    }
    // The camera keeps seeing the code until the screen is gone.
    _done = true;
    closeRoute(context, link);
  }

  @override
  Widget build(BuildContext context) {
    final problem = _problem;
    return Scaffold(
      appBar: AppBar(title: const Text('Scan QR code')),
      body: Column(
        children: [
          Expanded(child: ref.watch(scannerProvider)(_onText)),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                problem ?? 'Run "docker-mobile-agent pair" on the server and point the camera at the code it shows.',
                textAlign: TextAlign.center,
                style: problem == null ? null : TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _CameraScanner extends StatefulWidget {
  const _CameraScanner(this.onText);
  final void Function(String text) onText;

  @override
  State<_CameraScanner> createState() => _CameraScannerState();
}

class _CameraScannerState extends State<_CameraScanner> {
  final _controller = MobileScannerController(formats: const [BarcodeFormat.qrCode]);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MobileScanner(
        controller: _controller,
        onDetect: (capture) {
          for (final code in capture.barcodes) {
            final text = code.rawValue;
            if (text != null) widget.onText(text);
          }
        },
        errorBuilder: (context, error) => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              error.errorCode == MobileScannerErrorCode.permissionDenied
                  ? 'The app may not use the camera. Allow it in the system settings, or go back and enter the pairing code.'
                  : 'The camera cannot be used. Go back and enter the pairing code.',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
}
