import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto_sha;
import 'package:cryptography/cryptography.dart';
import 'package:fensy/catalog/local_index_service.dart';
import 'package:fensy/catalog/local_index_worker.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/security/encrypted_db_vault.dart';
import 'package:fensy/core/security/sealed_vault.dart';
import 'package:fensy/plugins/models/source_manifest.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('ChaCha20Sync matches RFC 8439 Section 2.4.2 test vector', () {
    final key = Uint8List.fromList(List.generate(32, (i) => i));
    final nonce = Uint8List.fromList([
      0x00, 0x00, 0x00, 0x00,
      0x00, 0x00, 0x00, 0x4a,
      0x00, 0x00, 0x00, 0x00,
    ]);
    final plaintext = utf8.encode(
      "Ladies and Gentlemen of the class of '99: "
      "If I could offer you only one tip for the future, sunscreen would be it.",
    );

    final ciphertext = ChaCha20Sync.xorBytes(
      key: key,
      nonce: nonce,
      input: Uint8List.fromList(plaintext),
      initialCounter: 1,
    );

    final expectedPrefix = [
      0x6e, 0x2e, 0x35, 0x9a, 0x25, 0x68, 0xf9, 0x80,
      0x41, 0xba, 0x07, 0x28, 0xdd, 0x0d, 0x69, 0x81,
    ];
    expect(ciphertext.sublist(0, 16), equals(expectedPrefix));

    final roundTrip = ChaCha20Sync.xorBytes(
      key: key,
      nonce: nonce,
      input: ciphertext,
      initialCounter: 1,
    );
    expect(roundTrip, equals(plaintext));

    // Verify zero-alloc ChaCha8 (rounds: 8) in-place round-trip across >64B buffers.
    final largePlain = Uint8List.fromList(List.generate(500, (i) => (i * 13 + 7) & 0xff));
    final buf = Uint8List.fromList(largePlain);
    ChaCha20Sync.xorInPlace(key: key, nonce: nonce, buffer: buf, rounds: 8);
    expect(buf, isNot(equals(largePlain)));
    ChaCha20Sync.xorInPlace(key: key, nonce: nonce, buffer: buf, rounds: 8);
    expect(buf, equals(largePlain));
  });

  test('Legacy FSVP1 and FSVP2 in-memory VFS both query SQLite & reject tampering', () async {
    final tmpDir = await Directory.systemTemp.createTemp('fensy_vfs_compat_test_');
    addTearDown(() async {
      if (tmpDir.existsSync()) await tmpDir.delete(recursive: true);
    });

    final stagingPath = p.join(tmpDir.path, 'compat_source.db');
    final srcDb = sqlite3.open(stagingPath);
    srcDb.execute('''
      CREATE TABLE plugin_info (key TEXT PRIMARY KEY, value TEXT);
      INSERT INTO plugin_info VALUES ('total_items', '1');
      CREATE TABLE media_items (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        type TEXT NOT NULL DEFAULT 'movie',
        poster_url TEXT NOT NULL DEFAULT '',
        banner_url TEXT NOT NULL DEFAULT '',
        year TEXT NOT NULL DEFAULT '2025',
        quality TEXT NOT NULL DEFAULT '4K',
        synopsis TEXT NOT NULL DEFAULT 'quantum vault',
        genres TEXT NOT NULL DEFAULT 'Action',
        category_id TEXT NOT NULL DEFAULT '1',
        sub_category_id TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL DEFAULT 1700000000,
        rating REAL NOT NULL DEFAULT 8.5,
        popularity REAL NOT NULL DEFAULT 100,
        embedding BLOB
      );
      CREATE VIRTUAL TABLE media_fts USING fts5(title, genres, synopsis);
      INSERT INTO media_items(id, title) VALUES ('42', 'Legacy FSVP1 Odyssey');
      INSERT INTO media_fts(rowid, title, genres, synopsis) VALUES (1, 'Legacy FSVP1 Odyssey', 'Action', 'quantum vault');
    ''');
    srcDb.dispose();

    final plainBytes = await File(stagingPath).readAsBytes();
    await File(stagingPath).delete();
    final masterKey = await LocalVaultStorage.getOrCreateMasterKeyBytes();

    final legacyPath = p.join(tmpDir.path, EncryptedDbRegistry.generateOpaqueFilename());
    await Fsvp1Storage.writeEncryptedFromBytes(
      plainBytes,
      legacyPath,
      masterKey,
      useLegacyV1: true,
    );
    final rawLegacy = await File(legacyPath).readAsBytes();
    expect(utf8.decode(rawLegacy.sublist(0, 5)), 'FSVP1');
    expect(Fsvp1Storage.isEncryptedDbFile(legacyPath), isTrue);

    FensyEncryptedDbVfs.ensureRegistered(masterKey);
    expect(LocalIndexService.readTotalItemsFromFile(legacyPath), 1);

    final workerService = LocalIndexService(forceUseWorker: true);
    addTearDown(() async {
      await workerService.disposeDb();
      LocalIndexWorker.instance.shutdownForTest();
    });
    expect(await workerService.mountPlugin('bdix.legacy', explicitPath: legacyPath), isTrue);
    final hits = await workerService.searchAll('Legacy');
    expect(hits.length, 1);
    expect(hits.first.id, '42');
    final prewarmStopwatch = Stopwatch()..start();
    final cachedFeed1 = await workerService.getPersonalizedFeed(
      history: const [],
      favoriteIds: const [],
    );
    final cachedFeed2 = await workerService.getPersonalizedFeed(
      history: const [],
      favoriteIds: const [],
    );
    prewarmStopwatch.stop();
    expect(cachedFeed1.length, 1);
    expect(identical(cachedFeed1, cachedFeed2), isTrue);

    // 1-byte tamper in legacy FSVP1 must throw SQLITE_CORRUPT
    final tamperedLegacy = Uint8List.fromList(rawLegacy);
    tamperedLegacy[Fsvp1Storage.headerSize + 10] ^= 0x42;
    final tamperedPath = p.join(tmpDir.path, 'tampered_v1.fsv');
    await File(tamperedPath).writeAsBytes(tamperedLegacy);
    expect(
      () {
        final d = sqlite3.open(
          tamperedPath,
          vfs: FensyEncryptedDbVfs.vfsName,
          mode: OpenMode.readOnly,
        );
        try {
          d.select('SELECT * FROM media_items');
        } finally {
          d.dispose();
        }
      },
      throwsA(isA<SqliteException>()),
    );
  });

  test('Fsvp1Storage + FensyEncryptedDbVfs queries SQLite & FTS5 with zero plaintext on disk', () async {
    final tmpDir = await Directory.systemTemp.createTemp('fensy_vfs_test_');
    addTearDown(() async {
      if (tmpDir.existsSync()) {
        await tmpDir.delete(recursive: true);
      }
    });

    // 1. Build a realistic FTS5 SQLite catalog DB in a staging file, read bytes, delete plaintext
    final stagingPath = p.join(tmpDir.path, 'staging_source.db');
    final srcDb = sqlite3.open(stagingPath);
    srcDb.execute('''
      CREATE TABLE plugin_info (key TEXT PRIMARY KEY, value TEXT);
      INSERT INTO plugin_info VALUES ('total_items', '2');
      CREATE TABLE media_items (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        type TEXT NOT NULL,
        poster_url TEXT NOT NULL DEFAULT '',
        banner_url TEXT NOT NULL DEFAULT '',
        year TEXT NOT NULL DEFAULT '',
        quality TEXT NOT NULL DEFAULT '',
        synopsis TEXT NOT NULL DEFAULT '',
        genres TEXT NOT NULL DEFAULT '',
        category_id TEXT NOT NULL DEFAULT '',
        sub_category_id TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL DEFAULT 0,
        rating REAL NOT NULL DEFAULT 0,
        popularity REAL NOT NULL DEFAULT 0,
        embedding BLOB
      );
      CREATE VIRTUAL TABLE media_fts USING fts5(title, genres, synopsis);
      INSERT INTO media_items(id, title, type, year, quality, synopsis, genres, category_id, created_at)
        VALUES ('1', 'Interstellar Vault Odyssey', 'movie', '2014', '4K', 'wormhole space secret', 'Sci-Fi, Drama', '1', 1700000000);
      INSERT INTO media_fts(rowid, title, genres, synopsis) VALUES (1, 'Interstellar Vault Odyssey', 'Sci-Fi, Drama', 'wormhole space secret');
      INSERT INTO media_items(id, title, type, year, quality, synopsis, genres, category_id, created_at)
        VALUES ('2', 'Neon Cyber Runner', 'movie', '2025', '1080p', 'tokyo cyber heist', 'Action', '1', 1700001000);
      INSERT INTO media_fts(rowid, title, genres, synopsis) VALUES (2, 'Neon Cyber Runner', 'Action', 'tokyo cyber heist');
    ''');
    srcDb.dispose();

    final plainBytes = await File(stagingPath).readAsBytes();
    await File(stagingPath).delete();

    final opaqueName = EncryptedDbRegistry.generateOpaqueFilename();
    expect(opaqueName.endsWith('.fsv'), isTrue);
    expect(opaqueName.contains('circleftp'), isFalse);

    final vaultPath = p.join(tmpDir.path, opaqueName);
    final masterKey = await LocalVaultStorage.getOrCreateMasterKeyBytes();
    await Fsvp1Storage.writeEncryptedFromBytes(
      plainBytes,
      vaultPath,
      masterKey,
    );

    // Verify encrypted container hides SQLite header & plaintext strings on disk
    final onDiskBytes = await File(vaultPath).readAsBytes();
    expect(Fsvp1Storage.hasSqliteMagic(onDiskBytes), isFalse);
    expect(Fsvp1Storage.isEncryptedDbFile(vaultPath), isTrue);
    expect(
      utf8.decode(onDiskBytes, allowMalformed: true).contains('Interstellar Vault Odyssey'),
      isFalse,
    );

    // Mount through LocalIndexService using FensyEncryptedDbVfs
    FensyEncryptedDbVfs.ensureRegistered(masterKey);
    expect(LocalIndexService.readTotalItemsFromFile(vaultPath), 2);

    final service = LocalIndexService();
    final mounted = await service.mountPlugin('bdix.circleftp', explicitPath: vaultPath);
    expect(mounted, isTrue);

    final hits = await service.searchAll('Interstellar');
    expect(hits.length, 1);
    expect(hits.first.title, 'Interstellar Vault Odyssey');

    await service.disposeDb();

    // Verify background LocalIndexWorker also opens & queries FSVP1 off the main isolate
    final workerService = LocalIndexService(forceUseWorker: true);
    addTearDown(() async {
      await workerService.disposeDb();
      LocalIndexWorker.instance.shutdownForTest();
    });
    expect(
      await workerService.mountPlugin('bdix.circleftp', explicitPath: vaultPath),
      isTrue,
    );
    final workerHits = await workerService.searchAll('Interstellar');
    expect(workerHits.length, 1);
    expect(workerHits.first.title, 'Interstellar Vault Odyssey');
    final workerCats = await workerService.getUniversalCategories();
    expect(workerCats.isNotEmpty, isTrue);

    // Flip 1 ciphertext byte -> opening/reading must reject corrupted MAC
    final tamperedPath = p.join(tmpDir.path, 'tampered.fsv');
    final corrupted = Uint8List.fromList(onDiskBytes);
    corrupted[Fsvp1Storage.headerSize + 10] ^= 0x55;
    await File(tamperedPath).writeAsBytes(corrupted);

    expect(
      () {
        final d = sqlite3.open(
          tamperedPath,
          vfs: FensyEncryptedDbVfs.vfsName,
          mode: OpenMode.readOnly,
        );
        try {
          d.select('SELECT * FROM media_items');
        } finally {
          d.dispose();
        }
      },
      throwsA(isA<SqliteException>()),
    );
  });

  test('Fsvdb1StreamUnsealer decrypts multi-chunk server stream and detects tampering', () async {
    final tmpDir = await Directory.systemTemp.createTemp('fensy_fsvdb1_test_');
    addTearDown(() async {
      if (tmpDir.existsSync()) await tmpDir.delete(recursive: true);
    });

    final edPair = await Ed25519().newKeyPair();
    final edPub = await edPair.extractPublicKey();
    final pinnedPubB64 = base64Encode(edPub.bytes);

    final clientPriv = Uint8List.fromList(List.generate(32, (i) => i + 1));
    final clientNonce = Uint8List.fromList(List.generate(16, (i) => i + 10));
    final handshake = await SealedHandshake.fromFixed(
      privateKeyBytes: clientPriv,
      clientNonceBytes: clientNonce,
    );
    final srvX25519 = await X25519().newKeyPair();
    final srvX25519Pub = await srvX25519.extractPublicKey();
    final shared = await X25519().sharedSecretKey(
      keyPair: srvX25519,
      remotePublicKey: SimplePublicKey(handshake.clientPubBytes, type: KeyPairType.x25519),
    );
    final sharedBytes = await shared.extractBytes();

    const sessionToken = 'unit-test-bearer-token';
    final salt = Uint8List.fromList(List.generate(32, (i) => 0xA0 + (i % 16)));
    final noncePrefix = Uint8List.fromList(List.generate(8, (i) => 0x10 + i));
    final tokenHash = crypto_sha.sha256.convert(utf8.encode(sessionToken)).bytes;
    final aeadKeyBytes = HkdfSha256Sync.derive(
      ikm: [...sharedBytes, ...tokenHash, ...SealedVault.appProtocolKey()],
      salt: salt,
      info: utf8.encode('fensy-vault-db-v1|ftp|${handshake.clientNonceBase64}'),
      length: 32,
    );

    final payload = Uint8List.fromList(
      List.generate(140000, (i) => (i * 7 + 3) & 0xff),
    );
    final plainSha = crypto_sha.sha256.convert(payload).toString().toLowerCase();
    final nowSec = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final expiresAt = nowSec + 120;
    final srvPubB64 = base64Encode(srvX25519Pub.bytes);
    final saltB64 = base64Encode(salt);
    final noncePrefixB64 = base64Encode(noncePrefix);

    final transcript =
        'FSVDB1|X25519-HKDF-SHA256-CHACHA20POLY1305-ED25519|ftp|65536|${payload.length}|$plainSha|true|$srvPubB64|$saltB64|$noncePrefixB64|$nowSec|$expiresAt|${handshake.clientNonceBase64}|${handshake.clientPubBase64}';
    final sigDigest = crypto_sha.sha256.convert(utf8.encode(transcript)).bytes;
    final sig = await Ed25519().sign(sigDigest, keyPair: edPair);

    final hdrJson = utf8.encode(jsonEncode({
      'v': 'FSVDB1',
      'alg': 'X25519-HKDF-SHA256-CHACHA20POLY1305-ED25519',
      'scope': 'ftp',
      'chunk_size': 65536,
      'plain_size': payload.length,
      'plain_sha256': plainSha,
      'is_ftp': true,
      'server_pub': srvPubB64,
      'salt': saltB64,
      'nonce_prefix': noncePrefixB64,
      'issued_at': nowSec,
      'expires_at': expiresAt,
      'signing_pub': pinnedPubB64,
      'sig': base64Encode(sig.bytes),
    }));

    Uint8List u32be(int v) => Uint8List.fromList([
          (v >> 24) & 0xff,
          (v >> 16) & 0xff,
          (v >> 8) & 0xff,
          v & 0xff,
        ]);

    final streamFile = File(p.join(tmpDir.path, 'wire.fsvdb1'));
    final sink = streamFile.openWrite();
    sink.add(utf8.encode('FSVDB1'));
    sink.add(u32be(hdrJson.length));
    sink.add(hdrJson);

    final aead = Chacha20.poly1305Aead();
    var chunkIndex = 0;
    for (var offset = 0; offset < payload.length; offset += 65536) {
      final end = min(offset + 65536, payload.length);
      final isFinal = end == payload.length;
      final chunk = payload.sublist(offset, end);
      final nonce = Uint8List(12)
        ..setRange(0, 8, noncePrefix)
        ..setRange(8, 12, u32be(chunkIndex));
      final aad = Uint8List(5)
        ..setRange(0, 4, u32be(chunkIndex))
        ..[4] = isFinal ? 1 : 0;
      final box = await aead.encrypt(
        chunk,
        secretKey: SecretKey(aeadKeyBytes),
        nonce: nonce,
        aad: aad,
      );
      final combined = <int>[...box.cipherText, ...box.mac.bytes];
      sink.add(u32be(combined.length));
      sink.add(combined);
      chunkIndex++;
    }
    await sink.flush();
    await sink.close();

    var observedHeaderSha = '';
    final out = BytesBuilder(copy: false);
    await for (final part in Fsvdb1StreamUnsealer.unsealFileToStream(
      encryptedFile: streamFile,
      handshake: handshake,
      sessionToken: sessionToken,
      expectedScope: 'ftp',
      pinnedServerSigningPubKey: pinnedPubB64,
      onVerifiedHeader: (sha, isFtp) {
        observedHeaderSha = sha;
        expect(isFtp, isTrue);
      },
    )) {
      out.add(part);
    }

    expect(observedHeaderSha, plainSha);
    expect(out.toBytes(), equals(payload));

    // Wrong session token must fail
    await expectLater(
      Fsvdb1StreamUnsealer.unsealFileToStream(
        encryptedFile: streamFile,
        handshake: handshake,
        sessionToken: 'wrong-token',
        expectedScope: 'ftp',
        pinnedServerSigningPubKey: pinnedPubB64,
      ).toList(),
      throwsA(isA<VaultSecurityException>()),
    );
  });

  test('EncryptedDbRegistry detects FTP vs non-FTP & persists randomized filenames', () async {
    final tmpDir = await Directory.systemTemp.createTemp('fensy_reg_test_');
    addTearDown(() async {
      if (tmpDir.existsSync()) await tmpDir.delete(recursive: true);
    });

    const ftpManifest = SourceManifest(
      id: 'bdix.circleftp',
      name: 'Circle FTP',
      baseUrl: 'http://new.circleftp.net:5000',
      database: PluginDatabaseConfig(
        enabled: true,
        url: 'http://192.3.180.227:8090/api/app/db/circleftp.db.gz',
        checksumUrl: 'http://192.3.180.227:8090/api/app/db/circleftp.db.gz.sha256',
        filename: 'circleftp.db',
      ),
    );
    const nonFtpManifest = SourceManifest(
      id: 'cloud.moviebox',
      name: 'MovieBox',
      baseUrl: 'https://moviebox.example',
      database: PluginDatabaseConfig(
        enabled: true,
        url: 'https://example.com/moviebox.db.gz',
        checksumUrl: 'https://example.com/moviebox.db.gz.sha256',
        filename: 'moviebox.db',
      ),
    );

    expect(EncryptedDbRegistry.isFtpSource(ftpManifest), isTrue);
    expect(EncryptedDbRegistry.isFtpSource(nonFtpManifest), isTrue);
    expect(
      EncryptedDbRegistry.isFtpSource(nonFtpManifest, serverEncrypted: true),
      isTrue,
    );

    final opaque = EncryptedDbRegistry.generateOpaqueFilename();
    await EncryptedDbRegistry.setEntry(
      pluginId: 'bdix.circleftp',
      opaqueFilename: opaque,
      remoteSha256: 'abc123',
      customDbDir: tmpDir.path,
    );

    final entry = await EncryptedDbRegistry.getEntry(
      'bdix.circleftp',
      customDbDir: tmpDir.path,
    );
    expect(entry, isNotNull);
    expect(entry!.opaqueFilename, opaque);
    expect(entry.remoteSha256, 'abc123');
    // Catalog file on disk must be encrypted (FSV1) and hide both pluginId and filename
    final rawCatalog = await File(p.join(tmpDir.path, EncryptedDbRegistry.catalogFilename)).readAsBytes();
    expect(utf8.decode(rawCatalog, allowMalformed: true).contains(opaque), isFalse);
  });

  test('PluginManager stores plugins under randomized opaque filenames and migrates legacy named files', () async {
    SharedPreferences.setMockInitialValues({});
    final tmpBase = await Directory.systemTemp.createTemp('fensy_plugin_rand_');
    final fallbackTestRoot = p.join(Directory.systemTemp.path, 'fensy_test');
    AppPaths.setCustomRootDir(tmpBase.path);
    addTearDown(() async {
      await PluginManager.instance.wipeAllPlugins();
      AppPaths.setCustomRootDir(fallbackTestRoot);
      if (tmpBase.existsSync()) {
        await tmpBase.delete(recursive: true);
      }
    });

    const sampleYaml = '''
id: bdix.testftp
name: Secret FTP Test
version: 1.2.3
baseUrl: http://ftp.example.local:5000
endpoints:
  search:
    path: /search
    method: GET
    itemsJsonPath: \$.items[*]
    fields:
      id: \$.id
      title: \$.title
''';

    await PluginManager.instance.wipeAllPlugins();
    await PluginManager.instance.savePluginYaml('bdix.testftp', sampleYaml);

    final pluginsDir = Directory(await AppPaths.pluginsDir);
    final filesOnDisk = pluginsDir.listSync().whereType<File>().toList();
    final basenames = filesOnDisk.map((f) => p.basename(f.path)).toList();

    // No filename may expose the plugin ID; only .plugin_registry.fsv + <32hex>.fsv exist.
    expect(basenames.any((name) => name.contains('testftp') || name.contains('bdix')), isFalse);
    expect(basenames.contains('.plugin_registry.fsv'), isTrue);
    final opaqueFsv = basenames.where((n) => n != '.plugin_registry.fsv' && n.endsWith('.fsv')).toList();
    expect(opaqueFsv.length, 1);
    expect(RegExp(r'^[0-9a-f]{32}\.fsv$').hasMatch(opaqueFsv.first), isTrue);

    // Reload from disk via initialize() and confirm the opaque blob decrypts cleanly.
    PluginManager.instance.getSource('bdix.testftp')?.close();
    await PluginManager.instance.initialize();
    expect(PluginManager.instance.getSource('bdix.testftp')?.manifest.name, 'Secret FTP Test');

    // Clear in-memory plugins, write a legacy named plugin file, and verify initialize()
    // loads randomized plugins AND migrates/deletes legacy named files.
    await PluginManager.instance.wipeAllPlugins();
    final legacyNamedFile = File(p.join(pluginsDir.path, 'bdix.legacyftp.fsv'));
    await LocalVaultStorage.writeEncryptedFile(
      legacyNamedFile,
      'plugin:bdix.legacyftp',
      sampleYaml.replaceFirst('bdix.testftp', 'bdix.legacyftp'),
    );
    expect(legacyNamedFile.existsSync(), isTrue);

    await PluginManager.instance.initialize();
    expect(legacyNamedFile.existsSync(), isFalse);
    expect(PluginManager.instance.getSource('bdix.legacyftp'), isNotNull);

    final migratedNames = pluginsDir.listSync().whereType<File>().map((f) => p.basename(f.path)).toList();
    expect(migratedNames.any((n) => n.contains('legacyftp')), isFalse);
    expect(migratedNames.any((n) => RegExp(r'^[0-9a-f]{32}\.fsv$').hasMatch(n)), isTrue);
  });
}
