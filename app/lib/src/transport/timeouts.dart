/// Socket connect / SSH handshake budget.
const Duration kConnectTimeout = Duration(seconds: 10);

/// Budget for a buffered request (applied in DockerApiClient).
const Duration kRequestTimeout = Duration(seconds: 30);

/// How often an open connection is checked while the app is on screen. When a
/// network goes away silently nothing ends the events stream, so without this
/// the app would go on showing old data as if it were connected.
const Duration kHeartbeatInterval = Duration(seconds: 15);

/// Budget for the answer to such a check.
const Duration kHeartbeatTimeout = Duration(seconds: 8);

/// Budget for daemon calls that legitimately run long (stop/restart bound by
/// StopTimeout, prunes, image/container/volume removal, disk usage).
const Duration kLongRequestTimeout = Duration(minutes: 10);

/// Budget for a stream's response headers to arrive (applied in transports).
/// Stream bodies never time out.
const Duration kStreamHeaderTimeout = Duration(seconds: 30);

/// An upload that sends nothing for this long is given up.
const Duration kUploadStall = Duration(seconds: 60);
