import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/api/frame_channel.dart';
import 'package:fl_clash/enum/enum.dart';

typedef OhosSocketEndpointResolver = Future<Map<String, String>?> Function();

/// Connects from the HarmonyOS Flutter UI process (`EntryAbility`) directly to
/// Concord's `concord_listen` Unix domain socket inside `VpnExtAbility`.
///
/// Wire protocol (`concord/crates/ipc/src/{auth,frame}.rs`):
/// - Every message is framed as `[4-byte little-endian u32 length][payload]`.
/// - Handshake (`concord-ipc/1`, 5s timeout, Dart acts as Initiator):
///   1. Initiator -> Responder: `[16_u32_le || initiator_nonce(16B)]`
///   2. Responder -> Initiator: `[48_u32_le || responder_nonce(16B) || proof(responder)]`
///   3. Initiator -> Responder: `[32_u32_le || proof(initiator)]`
///   where `proof(role) = HMAC-SHA256(token_ascii, "concord-ipc/1" || role || init_nonce || resp_nonce)`
///   with `role = 1` (Initiator) / `2` (Responder).
final class OhosSocketFrameChannel implements SessionFrameChannel {
  static const _label = 'concord-ipc/1';
  static const _initiatorRole = 1;
  static const _responderRole = 2;
  static const _nonceLen = 16;
  static const _proofLen = 32;
  static const _tokenLen = 32;
  static const _handshakeTimeout = Duration(seconds: 5);

  final OhosSocketEndpointResolver _resolveEndpoint;
  final StreamController<Uint8List> _frames =
      StreamController<Uint8List>.broadcast();
  final StreamController<ChannelEvent> _events =
      StreamController<ChannelEvent>.broadcast();

  final List<Completer<int>> _waiters = [];
  final List<Uint8List> _pendingFrames = [];

  Socket? _socket;
  StreamSubscription<Uint8List>? _socketSub;
  int _generation = 0;
  int? _connectedGeneration;
  bool _closed = false;

  OhosSocketFrameChannel({
    required OhosSocketEndpointResolver resolveEndpoint,
  }) : _resolveEndpoint = resolveEndpoint;

  @override
  Stream<Uint8List> get frames => _frames.stream;

  @override
  Stream<ChannelEvent> get events => _events.stream;

  @override
  int? get generation => _connectedGeneration;

  @override
  void connect() {
    if (_closed) {
      throw StateError('OHOS socket frame channel is closed');
    }
    _teardownSocket(emitDisconnect: false);
    final generation = ++_generation;
    unawaited(_dial(generation));
  }

  Future<void> _dial(int generation) async {
    Socket? socket;
    try {
      final (socketPath, token) = await _readEndpoint();
      if (_isStale(generation)) return;

      socket = await Socket.connect(
        InternetAddress(socketPath, type: InternetAddressType.unix),
        0,
        timeout: _handshakeTimeout,
      );
      if (_isStale(generation)) {
        socket.destroy();
        return;
      }

      final handshake = _HandshakeState(
        key: utf8.encode(token),
        initiatorNonce: _randomBytes(_nonceLen),
      );
      _socket = socket;
      _socketSub = _attachSocket(socket, generation, handshake);

      _writeFramed(socket, handshake.initiatorNonce);
      await handshake.done.future.timeout(
        _handshakeTimeout,
        onTimeout: () => throw TimeoutException(
          'Concord IPC handshake timed out',
          _handshakeTimeout,
        ),
      );
      if (_isStale(generation)) {
        _teardownSocket(emitDisconnect: false);
        return;
      }
      _finishConnect(socket, generation);
    } catch (error) {
      _failDial(socket, generation, error);
    }
  }

  Future<(String, String)> _readEndpoint() async {
    final endpoint = await _resolveEndpoint();
    final socketPath = endpoint?['socketPath']?.trim() ?? '';
    final token = endpoint?['token']?.trim() ?? '';
    if (socketPath.isEmpty || token.length != _tokenLen) {
      throw StateError('Invalid Concord OHOS socket endpoint');
    }
    return (socketPath, token);
  }

  StreamSubscription<Uint8List> _attachSocket(
    Socket socket,
    int generation,
    _HandshakeState handshake,
  ) {
    final reader = _FrameBuffer();
    return socket.listen(
      (chunk) => _onChunk(socket, generation, reader, handshake, chunk),
      onError: (Object error, StackTrace stackTrace) {
        if (!handshake.done.isCompleted) {
          handshake.done.completeError(error, stackTrace);
          return;
        }
        if (!_isStale(generation)) {
          _handleDisconnected(generation, error);
        }
      },
      onDone: () {
        if (!handshake.done.isCompleted) {
          handshake.done.completeError(
            const SocketException(
              'Concord Unix socket closed during handshake',
            ),
          );
          return;
        }
        if (!_isStale(generation)) {
          _handleDisconnected(generation, null);
        }
      },
      cancelOnError: true,
    );
  }

  void _onChunk(
    Socket socket,
    int generation,
    _FrameBuffer reader,
    _HandshakeState handshake,
    Uint8List chunk,
  ) {
    if (_isStale(generation)) return;
    reader.add(chunk);
    while (true) {
      final frame = reader.takeFrame();
      if (frame == null) break;
      if (!handshake.complete) {
        _handleHandshakeFrame(socket, frame, handshake);
        if (!handshake.complete) return;
      } else if (!_frames.isClosed) {
        _frames.add(frame);
      }
    }
  }

  void _handleHandshakeFrame(
    Socket socket,
    Uint8List frame,
    _HandshakeState handshake,
  ) {
    try {
      if (frame.length != _nonceLen + _proofLen) {
        throw const FormatException('Malformed concord-ipc handshake reply');
      }
      final responderNonce = frame.sublist(0, _nonceLen);
      final claimedProof = frame.sublist(_nonceLen);
      final expectedProof = _proof(
        handshake.key,
        _responderRole,
        handshake.initiatorNonce,
        responderNonce,
      );
      if (!_constantTimeEquals(expectedProof, claimedProof)) {
        throw StateError('Concord peer failed concord-ipc/1 token verification');
      }
      final ourProof = _proof(
        handshake.key,
        _initiatorRole,
        handshake.initiatorNonce,
        responderNonce,
      );
      _writeFramed(socket, ourProof);
      handshake.complete = true;
      if (!handshake.done.isCompleted) {
        handshake.done.complete();
      }
    } catch (error, stackTrace) {
      if (!handshake.done.isCompleted) {
        handshake.done.completeError(error, stackTrace);
      }
    }
  }

  void _finishConnect(Socket socket, int generation) {
    _connectedGeneration = generation;
    for (final frame in List<Uint8List>.of(_pendingFrames)) {
      _writeFramed(socket, frame);
    }
    _pendingFrames.clear();
    _completeWaiters(generation);
    if (!_events.isClosed) {
      _events.add(ChannelConnected(generation));
    }
  }

  void _failDial(Socket? socket, int generation, Object error) {
    if (socket != null && identical(_socket, socket)) {
      _teardownSocket(emitDisconnect: false);
    } else {
      socket?.destroy();
    }
    if (!_isStale(generation)) {
      commonPrint.log(
        'OHOS Concord socket connect failed: $error',
        logLevel: LogLevel.warning,
      );
      _failWaiters(error);
      if (!_events.isClosed) {
        _events.add(ChannelDisconnected(generation, error: error));
      }
    }
  }

  bool _isStale(int generation) => _closed || generation != _generation;

  void _handleDisconnected(int generation, Object? error) {
    _teardownSocket(emitDisconnect: false);
    _failWaiters(error ?? StateError('Concord socket disconnected'));
    if (!_events.isClosed) {
      _events.add(ChannelDisconnected(generation, error: error));
    }
  }

  void _teardownSocket({required bool emitDisconnect, Object? error}) {
    final activeGen = _connectedGeneration;
    _connectedGeneration = null;
    _pendingFrames.clear();
    unawaited(_socketSub?.cancel());
    _socketSub = null;
    final socket = _socket;
    _socket = null;
    if (socket != null) {
      socket.destroy();
    }
    if (emitDisconnect && activeGen != null && !_events.isClosed) {
      _events.add(ChannelDisconnected(activeGen, error: error));
    }
  }

  void _completeWaiters(int generation) {
    for (final waiter in List<Completer<int>>.of(_waiters)) {
      if (!waiter.isCompleted) {
        waiter.complete(generation);
      }
    }
    _waiters.clear();
  }

  void _failWaiters(Object error) {
    for (final waiter in List<Completer<int>>.of(_waiters)) {
      if (!waiter.isCompleted) {
        waiter.completeError(error);
      }
    }
    _waiters.clear();
  }

  @override
  Future<int> waitUntilConnected(Duration timeout) {
    final connected = _connectedGeneration;
    if (connected != null) {
      return Future<int>.value(connected);
    }
    if (_closed) {
      return Future<int>.error(
        StateError('OHOS socket frame channel is closed'),
      );
    }
    final completer = Completer<int>();
    _waiters.add(completer);
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _waiters.remove(completer);
        throw TimeoutException(
          'Timed out waiting for Concord OHOS Unix socket',
          timeout,
        );
      },
    );
  }

  @override
  void send(List<int> frame) {
    final bytes = frame is Uint8List ? frame : Uint8List.fromList(frame);
    final socket = _socket;
    if (_connectedGeneration != null && socket != null) {
      try {
        _writeFramed(socket, bytes);
      } catch (error) {
        final gen = _connectedGeneration;
        if (gen != null) {
          _handleDisconnected(gen, error);
        }
      }
      return;
    }
    if (!_closed && _generation > 0) {
      _pendingFrames.add(bytes);
    }
  }

  @override
  void disconnect([Object? error]) {
    ++_generation;
    _failWaiters(error ?? StateError('Concord OHOS socket disconnected'));
    _teardownSocket(emitDisconnect: true, error: error);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    ++_generation;
    _failWaiters(StateError('OHOS socket frame channel closed'));
    await _socketSub?.cancel();
    _socketSub = null;
    _teardownSocket(emitDisconnect: false);
    await _frames.close();
    await _events.close();
  }

  static void _writeFramed(Socket socket, Uint8List payload) {
    final header = ByteData(4)..setUint32(0, payload.length, Endian.little);
    final packet = Uint8List(4 + payload.length);
    packet.setRange(0, 4, header.buffer.asUint8List());
    packet.setRange(4, packet.length, payload);
    socket.add(packet);
  }

  static Uint8List _randomBytes(int length) {
    final random = Random.secure();
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[i] = random.nextInt(256);
    }
    return out;
  }

  static Uint8List _proof(
    List<int> key,
    int role,
    List<int> initiator,
    List<int> responder,
  ) {
    final data = BytesBuilder(copy: false)
      ..add(utf8.encode(_label))
      ..addByte(role)
      ..add(initiator)
      ..add(responder);
    return Uint8List.fromList(Hmac(sha256, key).convert(data.takeBytes()).bytes);
  }

  static bool _constantTimeEquals(List<int> expected, List<int> actual) {
    var diff = expected.length ^ actual.length;
    for (var i = 0; i < expected.length; i++) {
      final other = i < actual.length ? actual[i] : 0;
      diff |= expected[i] ^ other;
    }
    return diff == 0;
  }
}

final class _HandshakeState {
  final List<int> key;
  final Uint8List initiatorNonce;
  final Completer<void> done = Completer<void>();
  bool complete = false;

  _HandshakeState({required this.key, required this.initiatorNonce});
}

final class _FrameBuffer {
  Uint8List _buffer = Uint8List(0);
  int _offset = 0;

  int get _available => _buffer.length - _offset;

  void add(Uint8List chunk) {
    if (chunk.isEmpty) return;
    if (_available == 0) {
      _buffer = chunk;
      _offset = 0;
      return;
    }
    final next = Uint8List(_available + chunk.length);
    next.setRange(0, _available, _buffer, _offset);
    next.setRange(_available, next.length, chunk);
    _buffer = next;
    _offset = 0;
  }

  Uint8List? takeFrame() {
    if (_available < 4) return null;
    final length = ByteData.sublistView(
      _buffer,
      _offset,
      _offset + 4,
    ).getUint32(0, Endian.little);
    if (_available < 4 + length) return null;
    final payload = Uint8List.fromList(
      _buffer.sublist(_offset + 4, _offset + 4 + length),
    );
    _offset += 4 + length;
    if (_offset == _buffer.length) {
      _buffer = Uint8List(0);
      _offset = 0;
    }
    return payload;
  }
}
