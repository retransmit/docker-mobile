import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/api_version.dart';
import '../api/docker_api_client.dart';
import '../api/models/docker_event.dart';
import '../api/models/system_info.dart';
import '../storage/credential_store.dart';
import '../storage/profile_store.dart';
import '../transport/server_identity.dart';
import '../transport/timeouts.dart';
import '../transport/transport.dart';
import 'events_hub.dart';
import 'lifecycle_source.dart';
import 'reconnect_policy.dart';
import 'session_state.dart';
import 'transport_factory.dart';

/// Builds the API client for a transport; a null [apiVersion] sends unversioned paths.
typedef ClientFactory = DockerApiClient Function(Transport transport, String? apiVersion);

DockerApiClient _defaultClient(Transport transport, String? apiVersion) =>
    DockerApiClient(transport, apiVersion: apiVersion);

/// Owns the connection to one daemon: connects and probes it, keeps an
/// events stream open as the liveness signal, reconnects with backoff when
/// that stream dies, and pauses in the background.
class DockerSession extends StateNotifier<SessionState> {
  DockerSession({
    required TransportFactory transportFactory,
    required ReconnectPolicy policy,
    required LifecycleSource lifecycle,
    required Invalidator invalidator,
    required ProfileStore profileStore,
    ClientFactory? clientFactory,
    void Function(DockerEvent)? onEvent,
    void Function()? onNewSession,
    void Function()? onProfilesChanged,
    Duration eventsDebounce = const Duration(milliseconds: 500),
    Duration dashboardDebounce = const Duration(seconds: 2),
    Duration heartbeat = kHeartbeatInterval,
  })  : _factory = transportFactory,
        // ignore: prefer_initializing_formals
        _heartbeat = heartbeat,
        // ignore: prefer_initializing_formals
        _policy = policy,
        // ignore: prefer_initializing_formals
        _lifecycle = lifecycle,
        // ignore: prefer_initializing_formals
        _invalidator = invalidator,
        _profiles = profileStore,
        _clientFactory = clientFactory ?? _defaultClient,
        // ignore: prefer_initializing_formals
        _onNewSession = onNewSession,
        // ignore: prefer_initializing_formals
        _onProfilesChanged = onProfilesChanged,
        super(const SessionState()) {
    _hub = EventsHub(
      open: (since) {
        final client = _client;
        if (client == null) {
          return Stream<DockerEvent>.error(const DockerError(DockerErrorKind.unknown, 'Not connected'));
        }
        return client.streamEvents(since: since);
      },
      onEvent: (e) => onEvent?.call(e),
      invalidator: invalidator,
      onLost: livenessLost,
      debounce: eventsDebounce,
      dashboardDebounce: dashboardDebounce,
    );
  }

  final TransportFactory _factory;
  final ReconnectPolicy _policy;
  final LifecycleSource _lifecycle;
  final Invalidator _invalidator;
  final ProfileStore _profiles;
  final ClientFactory _clientFactory;
  final void Function()? _onNewSession;
  final void Function()? _onProfilesChanged;
  late final EventsHub _hub;

  DockerApiClient? _client;
  Timer? _retryTimer;

  final Duration _heartbeat;
  Timer? _heartbeatTimer;

  /// Attempts used by reconnects whose events stream has not yet stayed up
  /// for the policy cap; the next loss continues from here.
  int _unsettled = 0;
  Timer? _settleTimer;
  StreamSubscription<AppLifecycleState>? _lifecycleSub;
  /// Generation of the reconnect attempt in flight, if any. An attempt left
  /// over from an older generation never blocks one for the current one.
  int? _attemptGeneration;

  /// Bumped by every connect/disconnect; async work started under an older
  /// generation discards its result.
  int _generation = 0;

  bool _current(int gen) => mounted && gen == _generation;

  /// The client on the current transport, or null while not connected. It is
  /// already the new one when listeners hear about a reconnect; providers
  /// derived from [state] catch up only after their own listener has run.
  DockerApiClient? get client => _client;

  /// Builds a transport for [profile], probes the daemon and goes live.
  /// Returns true when this attempt connected the session, and false when it
  /// failed (see `state.error`), was ignored because another attempt was
  /// already in flight, or was cancelled or superseded before it finished.
  /// Throws only [HostKeyMismatchException] and [ServerIdentityException]
  /// (and only while this attempt is still current): the user has to decide.
  Future<bool> connect(ConnectionProfile profile, {String? pinOverride}) async {
    if (state.status == SessionStatus.connecting) return false;
    _lifecycleSub ??= _lifecycle.changes.listen(_onLifecycle);
    _stopActivity();
    final previous = state.transport;
    final gen = ++_generation;
    final sessionId = state.sessionId + 1;
    state = SessionState(
      status: SessionStatus.connecting,
      profile: profile,
      sessionId: sessionId,
      foreground: state.foreground,
    );
    unawaited(_closeQuietly(previous));
    _onNewSession?.call();

    BuiltTransport? built;
    try {
      built = await _factory.build(profile, pinOverride: pinOverride);
      if (!_current(gen)) {
        await _closeQuietly(built.transport);
        return false;
      }
      final probe = await _probe(built.transport, profile);
      if (!_current(gen)) {
        await _closeQuietly(built.transport);
        return false;
      }
      final pinned = await _persistLearned(profile, pinOverride, built.presentedHostKey, probe.role);
      if (!_current(gen)) {
        await _closeQuietly(built.transport);
        return false;
      }
      _client = _clientFactory(built.transport, probe.apiVersion);
      state = state.copyWith(
        status: SessionStatus.connected,
        profile: pinned,
        transport: built.transport,
        apiVersion: probe.apiVersion,
        daemon: probe.daemon,
        role: probe.role,
        warning: _warningFor(probe.daemon.apiVersion),
        attempt: 0,
      );
      _hub.start();
      if (!state.foreground) _hub.pause();
      _scheduleHeartbeat();
      return true;
    } on HostKeyMismatchException {
      // A superseded handshake must not raise the trust dialog.
      if (!_current(gen)) return false;
      state = SessionState(profile: profile, sessionId: sessionId, foreground: state.foreground);
      rethrow;
    } catch (e) {
      final t = built?.transport;
      if (t != null) await _closeQuietly(t);
      if (!_current(gen)) return false;
      final error = _explained(e, profile);
      final identity = error.cause;
      state = SessionState(
        profile: profile,
        sessionId: sessionId,
        foreground: state.foreground,
        error: identity is ServerIdentityException ? null : error,
      );
      if (identity is ServerIdentityException) throw identity;
      return false;
    }
  }

  /// The events stream died (error or clean end): start reconnecting. A
  /// reconnect counts as recovered only once the stream has stayed up for
  /// the policy cap; a loss before that continues the attempt count, and
  /// fails the session when the limit is used up. A return to the
  /// foreground starts the count again.
  void livenessLost(DockerError error) {
    if (!mounted || state.status != SessionStatus.connected) return;
    // Drop pending refreshes too: they would hit the dead connection, and a reconnect refreshes everything.
    _hub.stop();
    _stopHeartbeat();
    _settleTimer?.cancel();
    _settleTimer = null;
    if (_unsettled >= _policy.maxAttempts) {
      state = state.copyWith(status: SessionStatus.failed, error: error);
      return;
    }
    state = state.copyWith(status: SessionStatus.reconnecting, attempt: _unsettled + 1, error: error);
    _scheduleAttempt();
  }

  /// From failed: try again now with a fresh attempt count.
  void retry() {
    if (state.status != SessionStatus.failed) return;
    _unsettled = 0;
    state = state.copyWith(status: SessionStatus.reconnecting, attempt: 1);
    unawaited(_attemptReconnect());
  }

  /// Drops the connection and returns to disconnected.
  Future<void> disconnect() async {
    _generation++;
    _stopActivity();
    final t = state.transport;
    state = SessionState(sessionId: state.sessionId, foreground: state.foreground);
    await _closeQuietly(t);
  }

  /// The UI showed [SessionState.warning]; clear it.
  void acknowledgeWarning() {
    if (state.warning != null) state = state.copyWith(clearWarning: true);
  }

  @override
  void dispose() {
    _generation++;
    _stopActivity();
    _lifecycleSub?.cancel();
    final t = state.transport;
    unawaited(_closeQuietly(t));
    super.dispose();
  }

  void _stopHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
  }

  void _scheduleHeartbeat() {
    _stopHeartbeat();
    if (!state.foreground || state.status != SessionStatus.connected) return;
    _heartbeatTimer = Timer(_heartbeat, () {
      _heartbeatTimer = null;
      unawaited(_checkAlive());
    });
  }

  /// Asks the daemon for a sign of life. Only a connection that does not work
  /// counts as lost: a daemon that answers with an error is there.
  Future<void> _checkAlive() async {
    final gen = _generation;
    final client = _client;
    if (client == null) return;
    bool stale() =>
        !_current(gen) ||
        !identical(client, _client) ||
        state.status != SessionStatus.connected ||
        !state.foreground;
    // A busy daemon can be slow once; it gets a second chance.
    for (var slow = 0;;) {
      if (stale()) return;
      try {
        await client.ping().timeout(kHeartbeatTimeout);
      } catch (e) {
        if (stale()) return;
        final error = DockerError.wrap(e);
        if (error.kind == DockerErrorKind.timeout && slow++ == 0) continue;
        if (error.kind == DockerErrorKind.network || error.kind == DockerErrorKind.timeout) {
          livenessLost(error);
          return;
        }
      }
      break;
    }
    if (!stale()) _scheduleHeartbeat();
  }

  void _stopActivity() {
    _stopHeartbeat();
    _retryTimer?.cancel();
    _retryTimer = null;
    _settleTimer?.cancel();
    _settleTimer = null;
    _unsettled = 0;
    _hub.stop();
    _client = null;
  }

  void _scheduleAttempt() {
    _retryTimer?.cancel();
    _retryTimer = null;
    if (!state.foreground || state.status != SessionStatus.reconnecting) return;
    _retryTimer = Timer(_policy.delay(state.attempt), () {
      _retryTimer = null;
      unawaited(_attemptReconnect());
    });
  }

  Future<void> _attemptReconnect() async {
    _retryTimer?.cancel();
    _retryTimer = null;
    final profile = state.profile;
    if (_attemptGeneration == _generation || profile == null) return;
    if (state.status != SessionStatus.reconnecting || !state.foreground) return;
    final gen = _generation;
    _attemptGeneration = gen;
    BuiltTransport? built;
    try {
      built = await _factory.build(profile);
      if (!_current(gen) || state.status != SessionStatus.reconnecting) {
        await _closeQuietly(built.transport);
        return;
      }
      final probe = await _probe(built.transport, profile);
      if (!_current(gen) || state.status != SessionStatus.reconnecting) {
        await _closeQuietly(built.transport);
        return;
      }
      var learned = profile;
      try {
        learned = await _persistLearned(profile, null, null, probe.role);
      } catch (_) {
        // The connection is fine. The role is in the state, and is saved the
        // next time.
      }
      if (!_current(gen) || state.status != SessionStatus.reconnecting) {
        await _closeQuietly(built.transport);
        return;
      }
      final old = state.transport;
      // Recovered only once the events stream has stayed up for the cap.
      _unsettled = state.attempt;
      _settleTimer?.cancel();
      _settleTimer = Timer(_policy.cap, () {
        _settleTimer = null;
        _unsettled = 0;
      });
      _client = _clientFactory(built.transport, probe.apiVersion);
      state = state.copyWith(
        status: SessionStatus.connected,
        profile: learned,
        transport: built.transport,
        apiVersion: probe.apiVersion,
        daemon: probe.daemon,
        role: probe.role,
        attempt: 0,
        clearError: true,
      );
      // Adopted: the catch below must not close it.
      built = null;
      unawaited(_closeQuietly(old));
      // The events stream first: a refresh that throws must not leave the session without it.
      if (state.foreground) _hub.resume();
      _scheduleHeartbeat();
      // What is on screen was fetched over the old transport: refresh it in place.
      _invalidator.all();
    } on HostKeyMismatchException {
      if (!_current(gen)) return;
      state = state.copyWith(
        status: SessionStatus.failed,
        error: const DockerError(
          DockerErrorKind.unauthorized,
          'Host key changed - reconnect from the Connections screen to review it',
        ),
      );
    } catch (e) {
      final t = built?.transport;
      if (t != null) await _closeQuietly(t);
      if (!_current(gen) || state.status != SessionStatus.reconnecting) return;
      final error = _explained(e, profile);
      if (!error.retryable || state.attempt >= _policy.maxAttempts) {
        state = state.copyWith(status: SessionStatus.failed, error: error);
      } else {
        state = state.copyWith(attempt: state.attempt + 1, error: error);
        _scheduleAttempt();
      }
    } finally {
      if (_attemptGeneration == gen) _attemptGeneration = null;
    }
  }

  void _onLifecycle(AppLifecycleState s) {
    if (!mounted) return;
    if (s == AppLifecycleState.paused) {
      if (!state.foreground) return;
      state = state.copyWith(foreground: false);
      // Pending refreshes too: they would fire in the background, possibly on a
      // connection that died there, and the return refreshes everything.
      _hub.stop();
      _stopHeartbeat();
      _retryTimer?.cancel();
      _retryTimer = null;
    } else if (s == AppLifecycleState.resumed) {
      if (state.foreground) return;
      state = state.copyWith(foreground: true);
      // What was closed on purpose in the background does not count against
      // the attempt limit: a loss found now is a new one.
      _settleTimer?.cancel();
      _settleTimer = null;
      _unsettled = 0;
      switch (state.status) {
        case SessionStatus.connected:
          unawaited(_checkAfterResume());
        case SessionStatus.reconnecting:
          unawaited(_attemptReconnect());
        case SessionStatus.disconnected:
        case SessionStatus.connecting:
        case SessionStatus.failed:
          break;
      }
    }
  }

  Future<void> _checkAfterResume() async {
    final gen = _generation;
    final client = _client;
    if (client == null) return;
    try {
      await client.ping();
      // An answer about a client that has been replaced says nothing about the connection in use.
      if (!_current(gen) || !identical(client, _client)) return;
      if (state.status != SessionStatus.connected || !state.foreground) return;
      _hub.resume();
      _scheduleHeartbeat();
      // The daemon keeps only a bounded backlog of events: what happened meanwhile may be gone from it.
      _invalidator.all();
    } catch (e) {
      if (!_current(gen) || !identical(client, _client)) return;
      livenessLost(DockerError.wrap(e));
    }
  }

  Future<({String apiVersion, VersionInfo daemon, AgentRole role})> _probe(
      Transport transport, ConnectionProfile profile) async {
    final raw = _clientFactory(transport, null);
    await raw.ping();
    final daemon = await raw.getVersion();
    final agent = profile.agent;
    final role = agent == null ? AgentRole.full : await _askRole(transport, agent.role);
    return (apiVersion: negotiateApiVersion(daemon.apiVersion), daemon: daemon, role: role);
  }

  /// What the agent lets this phone do. An agent that does not know the
  /// question is an older one, without levels; any other answer that says
  /// nothing leaves it at what is [known].
  Future<AgentRole> _askRole(Transport transport, AgentRole known) async {
    final response = await transport.get('/agent/v1/whoami').timeout(kRequestTimeout);
    if (response.statusCode == 401) throw DockerError.fromResponse(401, response.body);
    if (response.statusCode == 404) return AgentRole.full;
    if (response.statusCode != 200) return known;
    try {
      return AgentRole.parse(((jsonDecode(response.body) as Map)['device'] as Map)['role']);
    } catch (_) {
      return known;
    }
  }

  /// The error for [e], in the words that fit what [profile] is.
  DockerError _explained(Object e, ConnectionProfile profile) {
    final error = DockerError.wrap(e);
    final paired = profile.agent?.isDeviceToken ?? false;
    // An agent takes the valid token of a phone also from an address it
    // blocks. To a paired phone, being blocked means that it was removed. A
    // proxy in front of the agent has its own reasons, and its own words.
    final blocked = error.statusCode == 429 && error.message.contains('Too many failed attempts from this address');
    if (paired && (error.statusCode == 401 || blocked)) {
      return DockerError(error.kind, 'This phone was removed from the agent. Pair it again to use it.',
          statusCode: 401, cause: error.cause);
    }
    if (blocked) {
      return DockerError(error.kind, 'Too many failed attempts from this address. Try again in a few minutes.',
          statusCode: 429, cause: error.cause);
    }
    if (profile.kind == ConnectionKind.tls && error.message.contains('CERTIFICATE_VERIFY_FAILED')) {
      return DockerError(error.kind,
          'The certificate of the server is not trusted. If it comes from a CA of your own, as Docker\'s usually '
          'does, add the CA certificate to this connection.',
          cause: error.cause);
    }
    final identity = error.cause;
    // Paired with no certificate to remember means that the server had one
    // this phone trusts by itself. If that is gone, there is nothing the user
    // could compare: this is no question, it is an error.
    if (identity is ServerIdentityException && identity.expected == null && paired) {
      return const DockerError(DockerErrorKind.unauthorized,
          'The certificate of the server is no longer one this phone trusts. Nothing was sent. '
          'If the server was changed on purpose, pair again.');
    }
    if (identity is ServerIdentityException) {
      return DockerError(error.kind, '${error.message}. Reconnect from the Connections screen to look into it.',
          cause: error.cause);
    }
    return error;
  }

  /// Saves what this connect taught: a first-use or newly trusted SSH host
  /// key, the newly trusted certificate of an agent, and the agent's [role]
  /// for this phone.
  Future<ConnectionProfile> _persistLearned(
    ConnectionProfile profile,
    String? pinOverride,
    String? presented,
    AgentRole role,
  ) async {
    final agent = profile.agent;
    if (profile.kind == ConnectionKind.agent && agent != null) {
      final newPin = pinOverride ?? agent.pinnedFingerprint;
      if (newPin == agent.pinnedFingerprint && role == agent.role) return profile;
      return _save(profile.copyWith(agent: agent.copyWith(pinnedFingerprint: newPin, role: role)));
    }
    final ssh = profile.ssh;
    if (profile.kind != ConnectionKind.ssh || ssh == null) return profile;
    final newPin = pinOverride ?? ssh.pinnedHostKey ?? presented;
    if (newPin == null || newPin == ssh.pinnedHostKey) return profile;
    return _save(profile.copyWith(
      ssh: SshCredentials(
        host: ssh.host,
        port: ssh.port,
        username: ssh.username,
        authMethod: ssh.authMethod,
        password: ssh.password,
        privateKeyPem: ssh.privateKeyPem,
        passphrase: ssh.passphrase,
        pinnedHostKey: newPin,
      ),
    ));
  }

  Future<ConnectionProfile> _save(ConnectionProfile updated) async {
    await _profiles.update(updated);
    // It is stored whether or not this attempt is still wanted: the list has to show it.
    if (mounted) _onProfilesChanged?.call();
    return updated;
  }

  String? _warningFor(String daemonApiVersion) {
    if (daemonApiVersion.trim().isEmpty || !isBelowMinSupported(daemonApiVersion)) return null;
    return 'This daemon speaks Docker API $daemonApiVersion. docker-mobile is tested with '
        '$kMinSupportedApiVersion and newer, so some features may not work.';
  }

  static Future<void> _closeQuietly(Transport? transport) async {
    try {
      await transport?.close();
    } catch (_) {
      // best-effort teardown
    }
  }
}
