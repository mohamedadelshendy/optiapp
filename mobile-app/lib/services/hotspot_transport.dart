import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class DiscoveredServer {
  final String host;
  final int tcpPort;
  final bool usedFallback;

  const DiscoveredServer({
    required this.host,
    required this.tcpPort,
    this.usedFallback = false,
  });
}

class TransferResult {
  final String savedFileName;
  final String serverHost;
  final int serverPort;
  final int bytesSent;
  final Duration elapsed;

  const TransferResult({
    required this.savedFileName,
    required this.serverHost,
    required this.serverPort,
    required this.bytesSent,
    required this.elapsed,
  });
}

/// Handles zero-config UDP Hotspot server discovery with endpoint caching
/// and single-write framed TCP JPEG transfer to the Rust desktop receiver.
class HotspotTransport {
  static const String defaultHotspotGateway = '192.168.137.1';
  static const int defaultTcpPort = 8080;
  static const int defaultUdpPort = 8888;
  static const String discoveryPing = 'DISCOVER_CAPTURE_SERVER';
  static const List<int> magicBytes = <int>[0x4F, 0x50, 0x54, 0x49]; // "OPTI"
  static const int protocolVersion = 1;

  DiscoveredServer? _cachedServer;
  int? _cachedUdpPort;

  void invalidateCache() {
    _cachedServer = null;
    _cachedUdpPort = null;
  }

  /// Warms up UDP server discovery in the background so sending requires 0ms
  /// discovery wait when the user confirms a photo.
  Future<void> warmUpDiscovery({
    String manualIp = '',
    int tcpPort = defaultTcpPort,
    int udpPort = defaultUdpPort,
  }) async {
    try {
      await discoverServer(
        manualIp: manualIp,
        manualTcpPort: tcpPort,
        udpPort: udpPort,
        useCache: false,
      );
    } catch (_) {
      // Best-effort background warmup.
    }
  }

  /// Parses the UDP discovery response into a TCP port number.
  /// Accepts both `"8080"` and `"CAPTURE_SERVER:8080"`.
  static int? parseDiscoveryPort(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    final portText = trimmed.contains(':')
        ? trimmed.split(':').last.trim()
        : trimmed;
    final parsed = int.tryParse(portText);
    if (parsed == null || parsed <= 0 || parsed > 65535) {
      return null;
    }
    return parsed;
  }

  /// Builds the binary protocol header expected by the Rust desktop receiver:
  /// [4B "OPTI"][1B version=1][2B BE dir_len][dir_len B UTF-8 dir][8B BE file_size]
  static Uint8List buildTransferHeader({
    required int fileSize,
    String targetFolder = '',
  }) {
    final dirBytes = utf8.encode(targetFolder.trim());
    if (dirBytes.length > 1024) {
      throw ArgumentError('Target folder path exceeds 1024 UTF-8 bytes');
    }

    final header = ByteData(4 + 1 + 2 + dirBytes.length + 8);
    for (var i = 0; i < 4; i++) {
      header.setUint8(i, magicBytes[i]);
    }
    header.setUint8(4, protocolVersion);
    header.setUint16(5, dirBytes.length, Endian.big);

    final bytes = header.buffer.asUint8List();
    for (var i = 0; i < dirBytes.length; i++) {
      bytes[7 + i] = dirBytes[i];
    }

    header.setUint64(7 + dirBytes.length, fileSize, Endian.big);
    return bytes;
  }

  /// Discovers the Rust server on the local Wi-Fi Hotspot via UDP broadcast,
  /// subnet broadcast, and direct Windows Hotspot gateway ping, falling back
  /// to `192.168.137.1` if UDP broadcast replies are filtered.
  Future<DiscoveredServer> discoverServer({
    String manualIp = '',
    int manualTcpPort = defaultTcpPort,
    int udpPort = defaultUdpPort,
    Duration timeout = const Duration(milliseconds: 700),
    bool useCache = true,
  }) async {
    final trimmedIp = manualIp.trim();
    if (trimmedIp.isNotEmpty) {
      return DiscoveredServer(
        host: trimmedIp,
        tcpPort: manualTcpPort,
        usedFallback: false,
      );
    }

    if (useCache && _cachedServer != null && _cachedUdpPort == udpPort) {
      return _cachedServer!;
    }

    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.broadcastEnabled = true;

      final targets = await _collectDiscoveryTargets();
      final payload = utf8.encode(discoveryPing);
      final completer = Completer<DiscoveredServer?>();

      late final StreamSubscription<RawSocketEvent> sub;
      sub = socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final datagram = socket?.receive();
        if (datagram == null) return;

        final text = utf8.decode(datagram.data, allowMalformed: true);
        final port = parseDiscoveryPort(text);
        if (port != null && !completer.isCompleted) {
          completer.complete(
            DiscoveredServer(
              host: datagram.address.address,
              tcpPort: port,
              usedFallback: false,
            ),
          );
        }
      });

      void sendPings() {
        for (final target in targets) {
          try {
            socket?.send(payload, target, udpPort);
          } catch (_) {
            // Ignore unreachable interface targets; other candidates remain active.
          }
        }
      }

      sendPings();
      final retryTimer = Timer(const Duration(milliseconds: 220), sendPings);
      final timeoutTimer = Timer(timeout, () {
        if (!completer.isCompleted) {
          completer.complete(null);
        }
      });

      final found = await completer.future;
      retryTimer.cancel();
      timeoutTimer.cancel();
      await sub.cancel();

      if (found != null) {
        _cachedServer = found;
        _cachedUdpPort = udpPort;
        return found;
      }
    } catch (_) {
      // Fall through to Windows Mobile Hotspot gateway fallback.
    } finally {
      socket?.close();
    }

    final fallback = DiscoveredServer(
      host: defaultHotspotGateway,
      tcpPort: manualTcpPort,
      usedFallback: true,
    );
    _cachedServer = fallback;
    _cachedUdpPort = udpPort;
    return fallback;
  }

  /// Sends JPEG bytes to the Rust desktop server using the cached route first
  /// (falling back to fresh discovery on stale socket failure) and awaits ACK.
  Future<TransferResult> sendPhoto({
    required Uint8List jpegBytes,
    String manualIp = '',
    int tcpPort = defaultTcpPort,
    int udpPort = defaultUdpPort,
    String targetFolder = '',
  }) async {
    final stopwatch = Stopwatch()..start();
    final header = buildTransferHeader(
      fileSize: jpegBytes.length,
      targetFolder: targetFolder,
    );

    final packetBuilder = BytesBuilder(copy: false)
      ..add(header)
      ..add(jpegBytes);
    final packet = packetBuilder.takeBytes();

    final usingAuto = manualIp.trim().isEmpty;
    final hadCached = usingAuto && _cachedServer != null;

    var server = await discoverServer(
      manualIp: manualIp,
      manualTcpPort: tcpPort,
      udpPort: udpPort,
      useCache: true,
    );

    try {
      return await _transmitPacket(
        server: server,
        packet: packet,
        payloadLen: jpegBytes.length,
        stopwatch: stopwatch,
      );
    } catch (_) {
      if (!hadCached) rethrow;
      // Cached host/port may be stale after hotspot reconnect; rediscover once.
      invalidateCache();
      server = await discoverServer(
        manualIp: manualIp,
        manualTcpPort: tcpPort,
        udpPort: udpPort,
        useCache: false,
      );
      return await _transmitPacket(
        server: server,
        packet: packet,
        payloadLen: jpegBytes.length,
        stopwatch: stopwatch,
      );
    }
  }

  Future<TransferResult> _transmitPacket({
    required DiscoveredServer server,
    required Uint8List packet,
    required int payloadLen,
    required Stopwatch stopwatch,
  }) async {
    final socket = await Socket.connect(
      server.host,
      server.tcpPort,
      timeout: const Duration(seconds: 3),
    );

    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
      socket.add(packet);
      await socket.flush();

      final ackLine = await utf8.decoder
          .bind(socket)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 10));

      if (!ackLine.startsWith('OK')) {
        throw SocketException('Server rejected transfer: $ackLine');
      }

      final savedName = ackLine.contains(':')
          ? ackLine.split(':').sublist(1).join(':').trim()
          : 'capture.jpg';

      stopwatch.stop();
      return TransferResult(
        savedFileName: savedName,
        serverHost: server.host,
        serverPort: server.tcpPort,
        bytesSent: payloadLen,
        elapsed: stopwatch.elapsed,
      );
    } finally {
      await socket.close();
    }
  }

  /// Tests discovery + TCP reachability for the helper Settings screen.
  Future<String> testConnection({
    String manualIp = '',
    int tcpPort = defaultTcpPort,
    int udpPort = defaultUdpPort,
  }) async {
    invalidateCache();
    final server = await discoverServer(
      manualIp: manualIp,
      manualTcpPort: tcpPort,
      udpPort: udpPort,
      useCache: false,
    );

    final socket = await Socket.connect(
      server.host,
      server.tcpPort,
      timeout: const Duration(seconds: 3),
    );
    await socket.close();

    final mode = server.usedFallback
        ? 'gateway fallback'
        : (manualIp.trim().isNotEmpty ? 'manual IP' : 'UDP auto-discovery');
    return 'Connected to ${server.host}:${server.tcpPort} ($mode)';
  }

  Future<List<InternetAddress>> _collectDiscoveryTargets() async {
    final targets = <String, InternetAddress>{
      '255.255.255.255': InternetAddress('255.255.255.255'),
      defaultHotspotGateway: InternetAddress(defaultHotspotGateway),
    };

    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLinkLocal: false,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final parts = addr.address.split('.');
          if (parts.length == 4) {
            final subnetBroadcast = '${parts[0]}.${parts[1]}.${parts[2]}.255';
            targets[subnetBroadcast] = InternetAddress(subnetBroadcast);
            final subnetGateway = '${parts[0]}.${parts[1]}.${parts[2]}.1';
            targets[subnetGateway] = InternetAddress(subnetGateway);
          }
        }
      }
    } catch (_) {
      // Default targets above remain active.
    }

    return targets.values.toList(growable: false);
  }
}
