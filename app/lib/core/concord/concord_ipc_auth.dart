import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

const int _nonceLength = 16;
const int _proofLength = 32;
const String _label = 'concord-ipc/1';
const int _initiatorRole = 1;
const int _responderRole = 2;

final class ConcordIpcAuthException implements Exception {
  const ConcordIpcAuthException(this.message);

  final String message;

  @override
  String toString() => 'ConcordIpcAuthException: $message';
}

/// The listening (host) side of Concord's mutual-auth IPC handshake.
///
/// Matches `crates/ipc/src/auth.rs`: the Core dials first and sends a 16-byte
/// nonce; the host replies with its own 16-byte nonce plus a role-2 HMAC-SHA256
/// proof; the Core finishes with a role-1 proof. The session token itself is
/// never sent over the socket—only keyed into the HMAC proofs.
final class ConcordIpcHandshake {
  ConcordIpcHandshake(String token, {Random? random})
      : _key = utf8.encode(_validateToken(token)),
        _random = random ?? Random.secure();

  final List<int> _key;
  final Random _random;
  Uint8List? _initiatorNonce;
  Uint8List? _responderNonce;
  bool _complete = false;

  bool get isComplete => _complete;

  static String _validateToken(String token) {
    final valid = token.length == 32 &&
        RegExp(r'^[0-9a-f]{32}$').hasMatch(token);
    if (!valid) {
      throw const ConcordIpcAuthException(
        'Session token must be 32 lowercase hex digits',
      );
    }
    return token;
  }

  /// Generates a 128-bit session token encoded as 32 lowercase hex digits.
  static String generateToken({Random? random}) {
    final rng = random ?? Random.secure();
    return List<int>.generate(16, (_) => rng.nextInt(256))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  /// Advances the handshake with the next incoming framed payload.
  ///
  /// Returns the frame payload to write back on step 1, or `null` when the
  /// handshake completes on step 2.
  Uint8List? receive(Uint8List frame) {
    if (_complete) {
      throw const ConcordIpcAuthException('Handshake already complete');
    }
    final initiator = _initiatorNonce;
    if (initiator == null) {
      if (frame.length != _nonceLength) {
        throw const ConcordIpcAuthException(
          'Peer did not open handshake with a 16-byte nonce',
        );
      }
      final ours = Uint8List.fromList(
        List<int>.generate(_nonceLength, (_) => _random.nextInt(256)),
      );
      _initiatorNonce = Uint8List.fromList(frame);
      _responderNonce = ours;
      return Uint8List.fromList([
        ...ours,
        ..._proof(_responderRole, _initiatorNonce!, ours),
      ]);
    }
    if (frame.length != _proofLength) {
      throw const ConcordIpcAuthException(
        'Peer sent a malformed handshake proof',
      );
    }
    final expected = _proof(_initiatorRole, initiator, _responderNonce!);
    if (!_constantTimeEquals(expected, frame)) {
      throw const ConcordIpcAuthException(
        'Peer failed session token verification',
      );
    }
    _complete = true;
    return null;
  }

  List<int> _proof(int role, List<int> initiator, List<int> responder) {
    final data = BytesBuilder(copy: false)
      ..add(utf8.encode(_label))
      ..addByte(role)
      ..add(initiator)
      ..add(responder);
    return Hmac(sha256, _key).convert(data.takeBytes()).bytes;
  }
}

bool _constantTimeEquals(List<int> expected, List<int> actual) {
  var difference = expected.length ^ actual.length;
  for (var index = 0; index < expected.length; index++) {
    final other = index < actual.length ? actual[index] : 0;
    difference |= expected[index] ^ other;
  }
  return difference == 0;
}
