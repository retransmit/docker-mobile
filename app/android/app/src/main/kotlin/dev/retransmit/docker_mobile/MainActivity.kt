package dev.retransmit.docker_mobile

import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine

// The unlock prompt of the phone needs an activity with fragments.
class MainActivity : FlutterFragmentActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        PhoneChannel(this, flutterEngine.dartExecutor.binaryMessenger)
    }
}
