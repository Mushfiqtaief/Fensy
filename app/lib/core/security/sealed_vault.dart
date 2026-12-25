import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:crypto/crypto.dart' as crypto_sha;
import 'package:device_info_plus/device_info_plus.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:path/path.dart' as p;

/// Ephemeral X25519 + random nonce handshake generated per remote config fetch.
class SealedHandshake {
  SealedHandshake._({
    required this.keyPair,
    required this.clientPubBytes,
    required this.clientPubBase64,
    required this.clientNonceBytes,
    required this.clientNonceBase64,
  });

  final SimpleKeyPair keyPair;
  final List<int> clientPubBytes;
  final String clientPubBase64;
  final List<int> clientNonceBytes;
  final String clientNonceBase64;

  static Future<SealedHandshake> generate() async {
    final keyPair = await X25519().newKeyPair();
    final pubKey = await keyPair.extractPublicKey();
    final rng = Random.secure();
    final nonce = Uint8List.fromList(
      List<int>.generate(16, (_) => rng.nextInt(256)),
    );
    return SealedHandshake._(
      keyPair: keyPair,
      clientPubBytes: pubKey.bytes,
      clientPubBase64: base64Encode(pubKey.bytes),
      clientNonceBytes: nonce,
      clientNonceBase64: base64Encode(nonce),
    );
  }

  /// Deterministic constructor for unit / cross-platform vector testing.
  static Future<SealedHandshake> fromFixed({
    required List<int> privateKeyBytes,
    required List<int> clientNonceBytes,
  }) async {
    final keyPair = await X25519().newKeyPairFromSeed(privateKeyBytes);
    final pubKey = await keyPair.extractPublicKey();
    return SealedHandshake._(
      keyPair: keyPair,
      clientPubBytes: pubKey.bytes,
      clientPubBase64: base64Encode(pubKey.bytes),
      clientNonceBytes: clientNonceBytes,
      clientNonceBase64: base64Encode(clientNonceBytes),
    );
  }

  Map<String, String> get headers => {
        'X-Fensy-Client-PubKey': clientPubBase64,
        'X-Fensy-Client-Nonce': clientNonceBase64,
      };
}

class UnsealedVaultResult {
  final Map<String, dynamic> payload;
  final int chainHeight;
  final String chainHash;
  final String prevHash;
  final String serverSigningPub;

  const UnsealedVaultResult({
    required this.payload,
    required this.chainHeight,
    required this.chainHash,
    required this.prevHash,
    required this.serverSigningPub,
  });
}

class VaultSecurityException implements Exception {
  final String message;
  const VaultSecurityException(this.message);

  @override
  String toString() => 'VaultSecurityException: $message';
}

abstract final class SealedVault {
  static const String version = 'FSV1';
  static const int _clockSkewSeconds = 60;

  /// Matches Go `vault.AppProtocolKey()` bit-for-bit.
  static List<int> appProtocolKey() {
    final combined = <int>[
      0x9f, 0x3b, 0x71, 0xd4, 0x22, 0x8e, 0x5c, 0x0a,
      0x6e, 0x19, 0xa5, 0x47, 0xc3, 0x01, 0xf8, 0xb2,
      0x44, 0xd9, 0x12, 0x6b, 0x85, 0xe7, 0x39, 0x5f,
      0x7a, 0xc0, 0x4e, 0x91, 0x16, 0x53, 0xde, 0x28,
      ...utf8.encode('fensy-vault-protocol-binding-v1'),
    ];
    return crypto_sha.sha256.convert(combined).bytes;
  }

  /// Verifies Ed25519 signature, anti-replay timestamp window, ledger binding,
  /// and decrypts ChaCha20-Poly1305 payload via X25519 + HKDF-SHA256.
  static Future<UnsealedVaultResult> unsealEnvelope({
    required Map<String, dynamic> envelope,
    required SealedHandshake handshake,
    required String sessionToken,
    required String expectedScope,
    String? pinnedServerSigningPubKey,
    int? nowUnixSeconds,
  }) async {
    final envVersion = envelope['version']?.toString() ?? '';
    if (envVersion != version) {
      throw VaultSecurityException('Unsupported vault version: $envVersion');
    }
    final scope = envelope['scope']?.toString() ?? '';
    if (scope != expectedScope) {
      throw VaultSecurityException('Vault scope mismatch: $scope');
    }

    final issuedAt = (envelope['issued_at'] as num?)?.toInt() ?? 0;
    final expiresAt = (envelope['expires_at'] as num?)?.toInt() ?? 0;
    final nowSec =
        nowUnixSeconds ?? (DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000);
    if (expiresAt + _clockSkewSeconds < nowSec ||
        issuedAt - _clockSkewSeconds > nowSec) {
      throw const VaultSecurityException(
          'Sealed config envelope expired or outside clock skew window');
    }

    final srvSignPubB64 = envelope['server_signing_pub']?.toString() ?? '';
    final srvSignPubBytes = _tryBase64(srvSignPubB64);
    if (srvSignPubBytes == null || srvSignPubBytes.length != 32) {
      throw const VaultSecurityException('Invalid server signing public key');
    }

    if (pinnedServerSigningPubKey != null &&
        pinnedServerSigningPubKey.trim().isNotEmpty) {
      final pinnedBytes = _tryBase64(pinnedServerSigningPubKey.trim());
      if (pinnedBytes == null ||
          pinnedBytes.length != 32 ||
          !_constantTimeEquals(srvSignPubBytes, pinnedBytes)) {
        throw const VaultSecurityException(
            'Server Ed25519 public key failed pinning verification');
      }
    }

    final srvEphPubB64 = envelope['server_ephemeral_pub']?.toString() ?? '';
    final srvEphBytes = _tryBase64(srvEphPubB64);
    if (srvEphBytes == null || srvEphBytes.length != 32) {
      throw const VaultSecurityException('Invalid server ephemeral public key');
    }

    final chainHeight = (envelope['chain_height'] as num?)?.toInt() ?? 0;
    final prevHash = envelope['prev_hash']?.toString() ?? '';
    final chainHash = envelope['chain_hash']?.toString() ?? '';
    final ctB64 = envelope['ciphertext']?.toString() ?? '';
    final sigB64 = envelope['signature']?.toString() ?? '';

    final ctBytes = _tryBase64(ctB64);
    final sigBytes = _tryBase64(sigB64);
    if (ctBytes == null || ctBytes.length < 16) {
      throw const VaultSecurityException('Invalid sealed ciphertext');
    }
    if (sigBytes == null || sigBytes.length != 64) {
      throw const VaultSecurityException('Invalid Ed25519 signature');
    }

    final aadStr =
        '$version|$scope|$issuedAt|$expiresAt|$srvEphPubB64|${handshake.clientPubBase64}|${handshake.clientNonceBase64}|$chainHash';
    final aadBytes = utf8.encode(aadStr);

    // 1. Verify Ed25519 signature over SHA256(aad || "|" || ctB64)
    final sigDigest = crypto_sha.sha256
        .convert(<int>[...aadBytes, ...utf8.encode('|$ctB64')]).bytes;
    final sigOk = await Ed25519().verify(
      sigDigest,
      signature: Signature(
        sigBytes,
        publicKey: SimplePublicKey(srvSignPubBytes, type: KeyPairType.ed25519),
      ),
    );
    if (!sigOk) {
      throw const VaultSecurityException(
          'Ed25519 authenticity verification failed');
    }

    // 2. X25519 shared secret + HKDF-SHA256 key derivation
    final sharedSecret = await X25519().sharedSecretKey(
      keyPair: handshake.keyPair,
      remotePublicKey:
          SimplePublicKey(srvEphBytes, type: KeyPairType.x25519),
    );
    final sharedBytes = await sharedSecret.extractBytes();

    final salt = crypto_sha.sha256.convert(<int>[
      ...utf8.encode(sessionToken),
      ...srvEphBytes,
      ...handshake.clientPubBytes,
      ...handshake.clientNonceBytes,
    ]).bytes;

    final ikm = <int>[...sharedBytes, ...appProtocolKey()];
    final infoBytes = utf8.encode('$version|$scope|$issuedAt|$expiresAt');

    final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 44);
    final derivedKey = await hkdf.deriveKey(
      secretKey: SecretKey(ikm),
      nonce: salt,
      info: infoBytes,
    );
    final derivedBytes = await derivedKey.extractBytes();
    final aeadKey = SecretKey(derivedBytes.sublist(0, 32));
    final aeadNonce = derivedBytes.sublist(32, 44);

    // 3. Decrypt & authenticate ChaCha20-Poly1305 AEAD
    final cipherLen = ctBytes.length - 16;
    final secretBox = SecretBox(
      ctBytes.sublist(0, cipherLen),
      nonce: aeadNonce,
      mac: Mac(ctBytes.sublist(cipherLen)),
    );

    final List<int> plainBytes;
    try {
      plainBytes = await Chacha20.poly1305Aead().decrypt(
        secretBox,
        secretKey: aeadKey,
        aad: aadBytes,
      );
    } catch (e) {
      throw VaultSecurityException('ChaCha20-Poly1305 decryption failed: $e');
    }

    final decoded = jsonDecode(utf8.decode(plainBytes));
    if (decoded is! Map<String, dynamic>) {
      throw const VaultSecurityException('Unsealed payload must be JSON object');
    }

    return UnsealedVaultResult(
      payload: decoded,
      chainHeight: chainHeight,
      chainHash: chainHash,
      prevHash: prevHash,
      serverSigningPub: srvSignPubB64,
    );
  }

  static List<int>? _tryBase64(String raw) {
    try {
      return base64Decode(raw);
    } catch (_) {
      return null;
    }
  }

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}

/// Encrypts local cached plugin/Mihomo blobs on disk using device-bound keys
/// derived via HKDF-SHA256 + ChaCha20-Poly1305 so raw `.yaml` never touches disk.
abstract final class LocalVaultStorage {
  static final List<int> _magic = utf8.encode('FSV1');
  static const int _saltLen = 32;
  static const int _nonceLen = 12;
  static const int _macLen = 16;
  static String? _cachedFingerprint;
  static String? _cachedLegacyFingerprint;

  /// Hardware-stable device fingerprint that survives Android OS / security OTA
  /// updates (avoids `androidInfo.id` and `androidInfo.fingerprint`).
  static Future<String> getDeviceFingerprint({String? overrideFingerprint}) async {
    if (overrideFingerprint != null && overrideFingerprint.isNotEmpty) {
      return overrideFingerprint;
    }
    if (_cachedFingerprint != null) return _cachedFingerprint!;

    final parts = <String>[Platform.operatingSystem, Platform.localHostname];
    if (!AppPaths.isTestEnvironment) {
      try {
        final infoPlugin = DeviceInfoPlugin();
        if (Platform.isWindows) {
          final w = await infoPlugin.windowsInfo;
          parts.add(w.deviceId);
          parts.add(w.computerName);
        } else if (Platform.isAndroid) {
          final a = await infoPlugin.androidInfo;
          parts.addAll([a.brand, a.device, a.hardware, a.model, a.product]);
        } else if (Platform.isLinux) {
          final l = await infoPlugin.linuxInfo;
          parts.add(l.machineId ?? '');
        } else if (Platform.isMacOS) {
          final m = await infoPlugin.macOsInfo;
          parts.add(m.systemGUID ?? '');
        }
      } catch (_) {}
    }

    _cachedFingerprint = parts.where((s) => s.isNotEmpty).join('|');
    return _cachedFingerprint!;
  }

  /// Legacy Android fingerprint (`a.id|a.fingerprint`) used prior to the stable
  /// hardware fingerprint migration. Returns `null` on non-Android platforms
  /// or when identical to [getDeviceFingerprint].
  static Future<String?> getLegacyDeviceFingerprint() async {
    if (!Platform.isAndroid || AppPaths.isTestEnvironment) return null;
    if (_cachedLegacyFingerprint != null) {
      return _cachedLegacyFingerprint!.isEmpty ? null : _cachedLegacyFingerprint;
    }
    final parts = <String>[Platform.operatingSystem, Platform.localHostname];
    try {
      final a = await DeviceInfoPlugin().androidInfo;
      parts.add(a.id);
      parts.add(a.fingerprint);
    } catch (_) {}
    final legacy = parts.where((s) => s.isNotEmpty).join('|');
    final current = await getDeviceFingerprint();
    if (legacy == current || legacy.isEmpty) {
      _cachedLegacyFingerprint = '';
      return null;
    }
    _cachedLegacyFingerprint = legacy;
    return legacy;
  }

  /// Derives a deterministic 32-byte device-bound master key suitable for
  /// synchronous per-page SQLite encryption (`Fsvp1Storage` / `FensyEncryptedDbVfs`).
  static Future<Uint8List> getOrCreateMasterKeyBytes({
    String? overrideFingerprint,
  }) async {
    final key = await _deriveLocalKey(
      label: 'FSVP1-MASTER-KEY',
      salt: utf8.encode('fensy-local-master-salt-v1'),
      overrideFingerprint: overrideFingerprint,
    );
    return Uint8List.fromList(await key.extractBytes());
  }

  /// Derives the legacy Android master key so existing locally encrypted DBs
  /// keep mounting without forcing a re-download after upgrade.
  static Future<Uint8List?> getLegacyMasterKeyBytes() async {
    final legacyFp = await getLegacyDeviceFingerprint();
    if (legacyFp == null) return null;
    return getOrCreateMasterKeyBytes(overrideFingerprint: legacyFp);
  }

  static Future<SecretKey> _deriveLocalKey({
    required String label,
    required List<int> salt,
    String? overrideFingerprint,
  }) async {
    final fp = await getDeviceFingerprint(overrideFingerprint: overrideFingerprint);
    final ikm = <int>[
      ...SealedVault.appProtocolKey(),
      ...utf8.encode(fp),
    ];
    final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
    return hkdf.deriveKey(
      secretKey: SecretKey(ikm),
      nonce: salt,
      info: utf8.encode('FSV1-LOCAL|$label'),
    );
  }

  static Future<Uint8List> sealString(
    String label,
    String plaintext, {
    String? overrideFingerprint,
  }) async {
    final rng = Random.secure();
    final salt = Uint8List.fromList(
      List<int>.generate(_saltLen, (_) => rng.nextInt(256)),
    );
    final nonce = Uint8List.fromList(
      List<int>.generate(_nonceLen, (_) => rng.nextInt(256)),
    );
    final key = await _deriveLocalKey(
      label: label,
      salt: salt,
      overrideFingerprint: overrideFingerprint,
    );
    final box = await Chacha20.poly1305Aead().encrypt(
      utf8.encode(plaintext),
      secretKey: key,
      nonce: nonce,
      aad: utf8.encode(label),
    );
    final out = BytesBuilder(copy: false)
      ..add(_magic)
      ..add(salt)
      ..add(nonce)
      ..add(box.cipherText)
      ..add(box.mac.bytes);
    return out.toBytes();
  }

  static Future<String> unsealString(
    String label,
    Uint8List blob, {
    String? overrideFingerprint,
  }) async {
    final headerLen = _magic.length + _saltLen + _nonceLen + _macLen;
    if (blob.length < headerLen) {
      throw const VaultSecurityException('Corrupted local vault blob (too short)');
    }
    for (var i = 0; i < _magic.length; i++) {
      if (blob[i] != _magic[i]) {
        throw const VaultSecurityException('Invalid local vault header magic');
      }
    }
    var offset = _magic.length;
    final salt = blob.sublist(offset, offset + _saltLen);
    offset += _saltLen;
    final nonce = blob.sublist(offset, offset + _nonceLen);
    offset += _nonceLen;
    final macStart = blob.length - _macLen;
    final cipherText = blob.sublist(offset, macStart);
    final macBytes = blob.sublist(macStart);

    final key = await _deriveLocalKey(
      label: label,
      salt: salt,
      overrideFingerprint: overrideFingerprint,
    );
    try {
      final plain = await Chacha20.poly1305Aead().decrypt(
        SecretBox(cipherText, nonce: nonce, mac: Mac(macBytes)),
        secretKey: key,
        aad: utf8.encode(label),
      );
      return utf8.decode(plain);
    } catch (e) {
      throw VaultSecurityException('Local vault decryption failed: $e');
    }
  }

  static Future<void> writeEncryptedFile(
    File file,
    String label,
    String plaintext,
  ) async {
    if (!await file.parent.exists()) {
      await file.parent.create(recursive: true);
    }
    final sealed = await sealString(label, plaintext);
    await file.writeAsBytes(sealed, flush: true);
    if (!Platform.isWindows) {
      try {
        await Process.run('chmod', ['600', file.path]);
      } catch (_) {}
    }
  }

  static Future<String?> readEncryptedFile(File file, String label) async {
    if (!await file.exists()) return null;
    try {
      final bytes = await file.readAsBytes();
      try {
        return await unsealString(label, bytes);
      } catch (primaryError) {
        final legacyFp = await getLegacyDeviceFingerprint();
        if (legacyFp == null) rethrow;
        final plain = await unsealString(
          label,
          bytes,
          overrideFingerprint: legacyFp,
        );
        // Migrate the legacy-sealed blob in place to the OS-update-stable key.
        try {
          await writeEncryptedFile(file, label, plain);
        } catch (_) {}
        return plain;
      }
    } catch (e) {
      AppLogger.warn('Vault', 'Discarding unreadable vault file ${p.basename(file.path)}: $e');
      return null;
    }
  }
}
