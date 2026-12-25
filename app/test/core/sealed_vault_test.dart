import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/core/security/sealed_vault.dart';
import 'package:path/path.dart' as p;

void main() {
  group('SealedVault FSV1 Go <-> Dart Interop', () {
    const goVectorJson =
        '{"version":"FSV1","alg":"X25519-HKDF-SHA256-CHACHA20POLY1305-ED25519",'
        '"scope":"bundle",'
        '"server_ephemeral_pub":"f72QSAXgQzL3V1SDHfQRJeXChbCkyJ7CHjD+LLpUPF0=",'
        '"server_signing_pub":"I7xUkSwebpLEqGglyGfif/3FVb/71CRPF6Jqv//ull0=",'
        '"issued_at":1795794000,"expires_at":1795794120,'
        '"chain_height":42,"prev_hash":"prevHash41","chain_hash":"chainHash42",'
        '"ciphertext":"c1q2M7DxaGlkg3lhz60QufKTfa1+ty28JS5UCHhng7FDnHGdq0TPIUgJcNbRrry03VltWpgQvp7FaEMs5C7AqY3hxGm1+tNB429qkmNhJ+IPhsPWO85+B6W0u/hIHR/NNP1Bq04=",'
        '"signature":"bzIY/4Mq+8pgHA4jmDdIX9zxd4iPAGQmFPFga+VT4kYD7TcljqaEYAVmLBeVhF9IzjPILfcdudqqnd0a0oKKAw=="}';
    const clientPrivB64 = 'ZmVkY2JhOTg3NjU0MzIxMGZlZGNiYTk4NzY1NDMyMTA=';
    const clientNonceB64 = 'Zml4ZWQxNmJ5dGVub25jZQ==';
    const pinnedPubB64 = 'I7xUkSwebpLEqGglyGfif/3FVb/71CRPF6Jqv//ull0=';

    test('unseals Go FSV1 envelope bit-for-bit with pinned Ed25519 verification', () async {
      final handshake = await SealedHandshake.fromFixed(
        privateKeyBytes: base64Decode(clientPrivB64),
        clientNonceBytes: base64Decode(clientNonceB64),
      );
      final envelope = jsonDecode(goVectorJson) as Map<String, dynamic>;

      final result = await SealedVault.unsealEnvelope(
        envelope: envelope,
        handshake: handshake,
        sessionToken: 'session-tok-abc',
        expectedScope: 'bundle',
        pinnedServerSigningPubKey: pinnedPubB64,
        nowUnixSeconds: 1795794030,
      );

      expect(result.chainHeight, 42);
      expect(result.chainHash, 'chainHash42');
      expect((result.payload['plugins'] as List).first['id'], 'bdix.circleftp');
      expect((result.payload['mihomo'] as Map)['content'], 'mode: rule\n');
    });

    test('rejects wrong token, wrong pinned Ed25519 key, tampered chainHash, and expired envelope', () async {
      final handshake = await SealedHandshake.fromFixed(
        privateKeyBytes: base64Decode(clientPrivB64),
        clientNonceBytes: base64Decode(clientNonceB64),
      );
      final baseEnvelope = jsonDecode(goVectorJson) as Map<String, dynamic>;

      await expectLater(
        SealedVault.unsealEnvelope(
          envelope: baseEnvelope,
          handshake: handshake,
          sessionToken: 'wrong-token',
          expectedScope: 'bundle',
          pinnedServerSigningPubKey: pinnedPubB64,
          nowUnixSeconds: 1795794030,
        ),
        throwsA(isA<VaultSecurityException>()),
      );

      await expectLater(
        SealedVault.unsealEnvelope(
          envelope: baseEnvelope,
          handshake: handshake,
          sessionToken: 'session-tok-abc',
          expectedScope: 'bundle',
          pinnedServerSigningPubKey: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
          nowUnixSeconds: 1795794030,
        ),
        throwsA(isA<VaultSecurityException>()),
      );

      final tampered = Map<String, dynamic>.from(baseEnvelope)
        ..['chain_hash'] = 'tampered';
      await expectLater(
        SealedVault.unsealEnvelope(
          envelope: tampered,
          handshake: handshake,
          sessionToken: 'session-tok-abc',
          expectedScope: 'bundle',
          pinnedServerSigningPubKey: pinnedPubB64,
          nowUnixSeconds: 1795794030,
        ),
        throwsA(isA<VaultSecurityException>()),
      );

      await expectLater(
        SealedVault.unsealEnvelope(
          envelope: baseEnvelope,
          handshake: handshake,
          sessionToken: 'session-tok-abc',
          expectedScope: 'bundle',
          pinnedServerSigningPubKey: pinnedPubB64,
          nowUnixSeconds: 1795794500,
        ),
        throwsA(isA<VaultSecurityException>()),
      );
    });
  });

  group('LocalVaultStorage Disk AEAD', () {
    test('seals config to .fsv without plaintext on disk and rejects byte tampering', () async {
      final tempDir = await Directory.systemTemp.createTemp('fensy_vault_test_');
      addTearDown(() async {
        try {
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        } catch (_) {}
      });

      const secretYaml = 'id: bdix.secret\nproxies:\n  - name: SECRET_BDIX_NODE\n';
      final file = File(p.join(tempDir.path, 'secret.fsv'));
      await LocalVaultStorage.writeEncryptedFile(file, 'plugin:bdix.secret', secretYaml);

      final rawBytes = await file.readAsBytes();
      final rawLatin1 = latin1.decode(rawBytes);
      expect(rawLatin1.startsWith('FSV1'), isTrue);
      expect(rawLatin1.contains('SECRET_BDIX_NODE'), isFalse);
      expect(rawLatin1.contains('bdix.secret'), isFalse);

      final decrypted = await LocalVaultStorage.readEncryptedFile(file, 'plugin:bdix.secret');
      expect(decrypted, secretYaml);

      // Corrupt 1 byte of ciphertext/tag -> AEAD must reject cleanly
      rawBytes[rawBytes.length - 5] ^= 0xff;
      await file.writeAsBytes(rawBytes, flush: true);
      final tamperedRead = await LocalVaultStorage.readEncryptedFile(file, 'plugin:bdix.secret');
      expect(tamperedRead, isNull);
    });
  });
}
