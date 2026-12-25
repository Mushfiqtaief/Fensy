import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto_sha;
import 'package:cryptography/cryptography.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/security/sealed_vault.dart';
import 'package:fensy/plugins/models/source_manifest.dart';

/// Synchronous RFC 8439 ChaCha20/ChaCha8 XOR stream cipher with zero per-block
/// heap allocations so SQLite VirtualFileSystem mounts and reads stay lock-free
/// and saturate native memory bandwidth.
abstract final class ChaCha20Sync {
  static int _rotl32(int v, int c) =>
      ((v << c) & 0xffffffff) | ((v & 0xffffffff) >>> (32 - c));

  static int _readU32LE(List<int> b, int offset) =>
      (b[offset] & 0xff) |
      ((b[offset + 1] & 0xff) << 8) |
      ((b[offset + 2] & 0xff) << 16) |
      ((b[offset + 3] & 0xff) << 24);

  /// XORs [buffer] in-place starting at [offset] for [length] bytes (defaults
  /// to `buffer.length - offset`). [rounds] must be an even positive integer
  /// (20 for standard RFC 8439 ChaCha20, 8 for high-throughput ChaCha8).
  static void xorInPlace({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List buffer,
    int offset = 0,
    int? length,
    int initialCounter = 1,
    int rounds = 20,
  }) {
    if (key.length != 32) {
      throw ArgumentError('ChaCha key must be 32 bytes');
    }
    if (nonce.length != 12) {
      throw ArgumentError('ChaCha nonce must be 12 bytes');
    }
    if (rounds < 2 || rounds.isOdd) {
      throw ArgumentError('ChaCha rounds must be an even integer >= 2');
    }
    final len = length ?? (buffer.length - offset);
    if (offset < 0 || len < 0 || offset + len > buffer.length) {
      throw RangeError('Invalid buffer range: offset=$offset len=$len');
    }
    if (len == 0) return;

    final k0 = _readU32LE(key, 0);
    final k1 = _readU32LE(key, 4);
    final k2 = _readU32LE(key, 8);
    final k3 = _readU32LE(key, 12);
    final k4 = _readU32LE(key, 16);
    final k5 = _readU32LE(key, 20);
    final k6 = _readU32LE(key, 24);
    final k7 = _readU32LE(key, 28);
    final n0 = _readU32LE(nonce, 0);
    final n1 = _readU32LE(nonce, 4);
    final n2 = _readU32LE(nonce, 8);

    const c0 = 0x61707865;
    const c1 = 0x3320646e;
    const c2 = 0x79622d32;
    const c3 = 0x6b206574;

    final doubleRounds = rounds >> 1;
    final ksBytes = Uint8List(64);
    final ksView = ByteData.sublistView(ksBytes);
    final end = offset + len;
    var counter = initialCounter;

    for (var pos = offset; pos < end; pos += 64) {
      final ctr = counter & 0xffffffff;
      counter++;

      var x0 = c0;
      var x1 = c1;
      var x2 = c2;
      var x3 = c3;
      var x4 = k0;
      var x5 = k1;
      var x6 = k2;
      var x7 = k3;
      var x8 = k4;
      var x9 = k5;
      var x10 = k6;
      var x11 = k7;
      var x12 = ctr;
      var x13 = n0;
      var x14 = n1;
      var x15 = n2;

      for (var r = 0; r < doubleRounds; r++) {
        // Column rounds
        x0 = (x0 + x4) & 0xffffffff; x12 = _rotl32(x12 ^ x0, 16);
        x8 = (x8 + x12) & 0xffffffff; x4 = _rotl32(x4 ^ x8, 12);
        x0 = (x0 + x4) & 0xffffffff; x12 = _rotl32(x12 ^ x0, 8);
        x8 = (x8 + x12) & 0xffffffff; x4 = _rotl32(x4 ^ x8, 7);

        x1 = (x1 + x5) & 0xffffffff; x13 = _rotl32(x13 ^ x1, 16);
        x9 = (x9 + x13) & 0xffffffff; x5 = _rotl32(x5 ^ x9, 12);
        x1 = (x1 + x5) & 0xffffffff; x13 = _rotl32(x13 ^ x1, 8);
        x9 = (x9 + x13) & 0xffffffff; x5 = _rotl32(x5 ^ x9, 7);

        x2 = (x2 + x6) & 0xffffffff; x14 = _rotl32(x14 ^ x2, 16);
        x10 = (x10 + x14) & 0xffffffff; x6 = _rotl32(x6 ^ x10, 12);
        x2 = (x2 + x6) & 0xffffffff; x14 = _rotl32(x14 ^ x2, 8);
        x10 = (x10 + x14) & 0xffffffff; x6 = _rotl32(x6 ^ x10, 7);

        x3 = (x3 + x7) & 0xffffffff; x15 = _rotl32(x15 ^ x3, 16);
        x11 = (x11 + x15) & 0xffffffff; x7 = _rotl32(x7 ^ x11, 12);
        x3 = (x3 + x7) & 0xffffffff; x15 = _rotl32(x15 ^ x3, 8);
        x11 = (x11 + x15) & 0xffffffff; x7 = _rotl32(x7 ^ x11, 7);

        // Diagonal rounds
        x0 = (x0 + x5) & 0xffffffff; x15 = _rotl32(x15 ^ x0, 16);
        x10 = (x10 + x15) & 0xffffffff; x5 = _rotl32(x5 ^ x10, 12);
        x0 = (x0 + x5) & 0xffffffff; x15 = _rotl32(x15 ^ x0, 8);
        x10 = (x10 + x15) & 0xffffffff; x5 = _rotl32(x5 ^ x10, 7);

        x1 = (x1 + x6) & 0xffffffff; x12 = _rotl32(x12 ^ x1, 16);
        x11 = (x11 + x12) & 0xffffffff; x6 = _rotl32(x6 ^ x11, 12);
        x1 = (x1 + x6) & 0xffffffff; x12 = _rotl32(x12 ^ x1, 8);
        x11 = (x11 + x12) & 0xffffffff; x6 = _rotl32(x6 ^ x11, 7);

        x2 = (x2 + x7) & 0xffffffff; x13 = _rotl32(x13 ^ x2, 16);
        x8 = (x8 + x13) & 0xffffffff; x7 = _rotl32(x7 ^ x8, 12);
        x2 = (x2 + x7) & 0xffffffff; x13 = _rotl32(x13 ^ x2, 8);
        x8 = (x8 + x13) & 0xffffffff; x7 = _rotl32(x7 ^ x8, 7);

        x3 = (x3 + x4) & 0xffffffff; x14 = _rotl32(x14 ^ x3, 16);
        x9 = (x9 + x14) & 0xffffffff; x4 = _rotl32(x4 ^ x9, 12);
        x3 = (x3 + x4) & 0xffffffff; x14 = _rotl32(x14 ^ x3, 8);
        x9 = (x9 + x14) & 0xffffffff; x4 = _rotl32(x4 ^ x9, 7);
      }

      ksView.setUint32(0, (x0 + c0) & 0xffffffff, Endian.little);
      ksView.setUint32(4, (x1 + c1) & 0xffffffff, Endian.little);
      ksView.setUint32(8, (x2 + c2) & 0xffffffff, Endian.little);
      ksView.setUint32(12, (x3 + c3) & 0xffffffff, Endian.little);
      ksView.setUint32(16, (x4 + k0) & 0xffffffff, Endian.little);
      ksView.setUint32(20, (x5 + k1) & 0xffffffff, Endian.little);
      ksView.setUint32(24, (x6 + k2) & 0xffffffff, Endian.little);
      ksView.setUint32(28, (x7 + k3) & 0xffffffff, Endian.little);
      ksView.setUint32(32, (x8 + k4) & 0xffffffff, Endian.little);
      ksView.setUint32(36, (x9 + k5) & 0xffffffff, Endian.little);
      ksView.setUint32(40, (x10 + k6) & 0xffffffff, Endian.little);
      ksView.setUint32(44, (x11 + k7) & 0xffffffff, Endian.little);
      ksView.setUint32(48, (x12 + ctr) & 0xffffffff, Endian.little);
      ksView.setUint32(52, (x13 + n0) & 0xffffffff, Endian.little);
      ksView.setUint32(56, (x14 + n1) & 0xffffffff, Endian.little);
      ksView.setUint32(60, (x15 + n2) & 0xffffffff, Endian.little);

      final blockEnd = min(pos + 64, end);
      for (var i = pos; i < blockEnd; i++) {
        buffer[i] ^= ksBytes[i - pos];
      }
    }
  }

  static Uint8List xorBytes({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List input,
    int initialCounter = 1,
    int rounds = 20,
  }) {
    final out = Uint8List.fromList(input);
    xorInPlace(
      key: key,
      nonce: nonce,
      buffer: out,
      initialCounter: initialCounter,
      rounds: rounds,
    );
    return out;
  }
}

/// Synchronous HKDF-SHA256 using `package:crypto`.
abstract final class HkdfSha256Sync {
  static Uint8List derive({
    required List<int> ikm,
    required List<int> salt,
    required List<int> info,
    required int length,
  }) {
    final prk = crypto_sha.Hmac(crypto_sha.sha256, salt).convert(ikm).bytes;
    final out = BytesBuilder(copy: false);
    var t = const <int>[];
    var counter = 1;
    while (out.length < length) {
      final input = <int>[...t, ...info, counter++];
      t = crypto_sha.Hmac(crypto_sha.sha256, prk).convert(input).bytes;
      out.add(t);
    }
    return Uint8List.fromList(out.toBytes().sublist(0, length));
  }

  static bool constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}

/// Authenticated local SQLite container supporting:
/// - `FSVP2` (default): Whole-file ChaCha8 stream encryption + streaming HMAC-SHA256.
/// - `FSVP1` (legacy): Per-16KiB page ChaCha20 + HMAC-SHA256.
/// Zero plaintext SQLite bytes ever touch disk; decrypted bytes live strictly in
/// memory for standard catalogs (<= 96 MiB) for zero-latency SQLite queries.
abstract final class Fsvp1Storage {
  static final List<int> magic = utf8.encode('FSVP1\x00\x00\x00');
  static final List<int> magicV2 = utf8.encode('FSVP2\x00\x00\x00');
  static const int headerSize = 84;
  static const int defaultPageSize = 16384;
  static const int defaultV2ChunkSize = 65536;
  static const int macSize = 32;
  static const List<int> _sqliteMagic = [
    0x53, 0x51, 0x4c, 0x69, 0x74, 0x65, 0x20, 0x66,
    0x6f, 0x72, 0x6d, 0x61, 0x74, 0x20, 0x33, 0x00,
  ];

  static bool hasSqliteMagic(List<int> bytes) {
    if (bytes.length < 16) return false;
    for (var i = 0; i < 16; i++) {
      if (bytes[i] != _sqliteMagic[i]) return false;
    }
    return true;
  }

  static bool _matchesMagic(List<int> hdr, List<int> expected) {
    if (hdr.length < 8) return false;
    for (var i = 0; i < 8; i++) {
      if (hdr[i] != expected[i]) return false;
    }
    return true;
  }

  static bool isEncryptedDbFile(String path) {
    if (path.isEmpty) return false;
    final f = File(path);
    if (!f.existsSync()) return false;
    RandomAccessFile? raf;
    try {
      if (f.lengthSync() < headerSize) return false;
      raf = f.openSync(mode: FileMode.read);
      final hdr = raf.readSync(8);
      return _matchesMagic(hdr, magic) || _matchesMagic(hdr, magicV2);
    } catch (_) {
      return false;
    } finally {
      try {
        raf?.closeSync();
      } catch (_) {}
    }
  }

  /// Human-readable container format label (`FSVP2`, `FSVP1`, `SQLite`, or `Unknown`).
  static String containerFormatLabel(String path) {
    if (path.isEmpty) return 'Unknown';
    final f = File(path);
    if (!f.existsSync()) return 'Unknown';
    RandomAccessFile? raf;
    try {
      raf = f.openSync(mode: FileMode.read);
      final hdr = raf.readSync(16);
      if (_matchesMagic(hdr, magicV2)) return 'FSVP2';
      if (_matchesMagic(hdr, magic)) return 'FSVP1';
      if (hasSqliteMagic(hdr)) return 'SQLite';
      return 'Unknown';
    } catch (_) {
      return 'Unknown';
    } finally {
      try {
        raf?.closeSync();
      } catch (_) {}
    }
  }

  static ({Uint8List encKey, Uint8List macKey}) deriveFileKeys(
    Uint8List masterKey,
    Uint8List salt,
  ) {
    final derived = HkdfSha256Sync.derive(
      ikm: masterKey,
      salt: salt,
      info: utf8.encode('FSVP1-DB-V1'),
      length: 64,
    );
    return (
      encKey: Uint8List.sublistView(derived, 0, 32),
      macKey: Uint8List.sublistView(derived, 32, 64),
    );
  }

  static ({Uint8List encKey, Uint8List macKey}) deriveFileKeysV2(
    Uint8List masterKey,
    Uint8List salt,
  ) {
    final derived = HkdfSha256Sync.derive(
      ikm: masterKey,
      salt: salt,
      info: utf8.encode('FSVP2-DB-V2'),
      length: 64,
    );
    return (
      encKey: Uint8List.sublistView(derived, 0, 32),
      macKey: Uint8List.sublistView(derived, 32, 64),
    );
  }

  static Uint8List _fileNonce(Uint8List salt) {
    final digest = crypto_sha.sha256
        .convert(<int>[...utf8.encode('FSVP2-NONCE'), ...salt]).bytes;
    return Uint8List.fromList(digest.sublist(0, 12));
  }

  static Uint8List _pageNonce(int pageIndex) {
    final bd = ByteData(12);
    bd.setUint32(0, pageIndex & 0xffffffff, Endian.little);
    bd.setUint32(4, (pageIndex >> 32) & 0xffffffff, Endian.little);
    return bd.buffer.asUint8List();
  }

  static Uint8List computePageMac(
    Uint8List macKey,
    int pageIndex,
    Uint8List nonce,
    Uint8List ciphertext,
  ) {
    final prefix = utf8.encode('FSVP1-PAGE');
    final idxBuf = ByteData(8);
    idxBuf.setUint32(0, pageIndex & 0xffffffff, Endian.little);
    idxBuf.setUint32(4, (pageIndex >> 32) & 0xffffffff, Endian.little);
    final payload = BytesBuilder(copy: false)
      ..add(prefix)
      ..add(idxBuf.buffer.asUint8List())
      ..add(nonce)
      ..add(ciphertext);
    return Uint8List.fromList(
      crypto_sha.Hmac(crypto_sha.sha256, macKey).convert(payload.toBytes()).bytes,
    );
  }

  static Uint8List computeHeaderMac(Uint8List macKey, Uint8List headerPrefix52) {
    final payload = <int>[...utf8.encode('FSVP1-HDR'), ...headerPrefix52];
    return Uint8List.fromList(
      crypto_sha.Hmac(crypto_sha.sha256, macKey).convert(payload).bytes,
    );
  }

  static Uint8List computeHeaderMacV2(
    Uint8List macKey,
    Uint8List headerPrefix52,
  ) {
    final payload = <int>[...utf8.encode('FSVP2-HDR'), ...headerPrefix52];
    return Uint8List.fromList(
      crypto_sha.Hmac(crypto_sha.sha256, macKey).convert(payload).bytes,
    );
  }

  static Uint8List computeChunkMacV2(
    Uint8List macKey,
    int chunkIndex,
    Uint8List ciphertext,
  ) {
    final idxBuf = ByteData(8);
    idxBuf.setUint32(0, chunkIndex & 0xffffffff, Endian.little);
    idxBuf.setUint32(4, (chunkIndex >> 32) & 0xffffffff, Endian.little);
    final payload = BytesBuilder(copy: false)
      ..add(utf8.encode('FSVP2-CHUNK'))
      ..add(idxBuf.buffer.asUint8List())
      ..add(ciphertext);
    return Uint8List.fromList(
      crypto_sha.Hmac(crypto_sha.sha256, macKey).convert(payload.toBytes()).bytes,
    );
  }

  static Uint8List _buildHeaderPrefix({
    required List<int> headerMagic,
    required int pageSize,
    required int plainSize,
    required Uint8List salt,
  }) {
    final buf = Uint8List(52);
    buf.setRange(0, 8, headerMagic);
    final bd = ByteData.sublistView(buf);
    bd.setUint32(8, pageSize, Endian.little);
    bd.setUint32(12, plainSize & 0xffffffff, Endian.little);
    bd.setUint32(16, (plainSize >> 32) & 0xffffffff, Endian.little);
    buf.setRange(20, 52, salt);
    return buf;
  }

  static Future<void> writeEncryptedFromStream(
    Stream<List<int>> plainStream,
    String targetPath,
    Uint8List masterKey, {
    int pageSize = defaultPageSize,
    bool useLegacyV1 = false,
  }) async {
    if (useLegacyV1) {
      await _writeLegacyV1FromStream(
        plainStream,
        targetPath,
        masterKey,
        pageSize: pageSize,
      );
      return;
    }

    final targetFile = File(targetPath);
    if (!await targetFile.parent.exists()) {
      await targetFile.parent.create(recursive: true);
    }

    final rng = Random.secure();
    final salt =
        Uint8List.fromList(List<int>.generate(32, (_) => rng.nextInt(256)));
    final keys = deriveFileKeysV2(masterKey, salt);
    final fileNonce = _fileNonce(salt);
    const chunkSize = defaultV2ChunkSize; // 65536 bytes == 1024 ChaCha blocks

    final partPath = '$targetPath.part_${rng.nextInt(1 << 30)}';
    final partFile = File(partPath);
    RandomAccessFile? raf;
    try {
      raf = await partFile.open(mode: FileMode.write);
      await raf.writeFrom(Uint8List(headerSize));

      final chunkBuf = Uint8List(chunkSize);
      var bufLen = 0;
      var chunkIndex = 0;
      var totalPlain = 0;
      var blockCounter = 1;
      var checkedSqliteMagic = false;

      void checkMagicPrefix(Uint8List bytes, int len) {
        if (checkedSqliteMagic) return;
        if (len < 16) {
          throw const FormatException(
              'Plaintext SQLite stream shorter than 16 bytes');
        }
        if (!hasSqliteMagic(bytes)) {
          throw const FormatException(
              'Decoded stream is not a valid SQLite database');
        }
        checkedSqliteMagic = true;
      }

      Future<void> flushChunk(int len) async {
        if (!checkedSqliteMagic) {
          checkMagicPrefix(chunkBuf, len);
        }
        ChaCha20Sync.xorInPlace(
          key: keys.encKey,
          nonce: fileNonce,
          buffer: chunkBuf,
          offset: 0,
          length: len,
          initialCounter: blockCounter,
          rounds: 8,
        );
        blockCounter += (len + 63) ~/ 64;
        final ctView =
            len == chunkSize ? chunkBuf : Uint8List.sublistView(chunkBuf, 0, len);
        final chunkMac = computeChunkMacV2(keys.macKey, chunkIndex, ctView);
        await raf!.writeFrom(ctView);
        await raf!.writeFrom(chunkMac);
        chunkIndex++;
      }

      await for (final chunk in plainStream) {
        if (chunk.isEmpty) continue;
        var srcOffset = 0;
        while (srcOffset < chunk.length) {
          final space = chunkSize - bufLen;
          final take = min(space, chunk.length - srcOffset);
          chunkBuf.setRange(bufLen, bufLen + take, chunk, srcOffset);
          bufLen += take;
          srcOffset += take;
          totalPlain += take;
          if (bufLen == chunkSize) {
            await flushChunk(chunkSize);
            bufLen = 0;
          }
        }
      }

      if (!checkedSqliteMagic && bufLen > 0) {
        checkMagicPrefix(chunkBuf, bufLen);
      }
      if (!checkedSqliteMagic) {
        throw const FormatException(
            'Decoded stream is empty / invalid SQLite database');
      }
      if (bufLen > 0) {
        await flushChunk(bufLen);
      }

      final prefix = _buildHeaderPrefix(
        headerMagic: magicV2,
        pageSize: chunkSize,
        plainSize: totalPlain,
        salt: salt,
      );
      final hdrMac = computeHeaderMacV2(keys.macKey, prefix);

      await raf.setPosition(0);
      await raf.writeFrom(prefix);
      await raf.writeFrom(hdrMac);
      await raf.flush();
      await raf.close();
      raf = null;

      if (await targetFile.exists()) {
        await targetFile.delete();
      }
      await partFile.rename(targetPath);
    } catch (e) {
      try {
        await raf?.close();
      } catch (_) {}
      try {
        if (await partFile.exists()) {
          await partFile.delete();
        }
      } catch (_) {}
      rethrow;
    }
  }

  static Future<void> _writeLegacyV1FromStream(
    Stream<List<int>> plainStream,
    String targetPath,
    Uint8List masterKey, {
    int pageSize = defaultPageSize,
  }) async {
    final targetFile = File(targetPath);
    if (!await targetFile.parent.exists()) {
      await targetFile.parent.create(recursive: true);
    }

    final rng = Random.secure();
    final salt = Uint8List.fromList(List<int>.generate(32, (_) => rng.nextInt(256)));
    final keys = deriveFileKeys(masterKey, salt);

    final partPath = '$targetPath.part_${rng.nextInt(1 << 30)}';
    final partFile = File(partPath);
    RandomAccessFile? raf;
    try {
      raf = await partFile.open(mode: FileMode.write);
      // Reserve header bytes; finalized with true plainSize at stream end.
      await raf.writeFrom(Uint8List(headerSize));

      final pageBuf = Uint8List(pageSize);
      var bufLen = 0;
      var pageIndex = 0;
      var totalPlain = 0;
      var checkedSqliteMagic = false;

      void checkMagicPrefix(Uint8List bytes, int len) {
        if (checkedSqliteMagic) return;
        if (len < 16) {
          throw const FormatException('Plaintext SQLite stream shorter than 16 bytes');
        }
        if (!hasSqliteMagic(bytes)) {
          throw const FormatException('Decoded stream is not a valid SQLite database');
        }
        checkedSqliteMagic = true;
      }

      Future<void> flushPage(Uint8List plain, int len) async {
        final slice = plain.sublist(0, len);
        if (pageIndex == 0) {
          checkMagicPrefix(slice, len);
        }
        final nonce = _pageNonce(pageIndex);
        final ct = ChaCha20Sync.xorBytes(
          key: keys.encKey,
          nonce: nonce,
          input: slice,
        );
        final mac = computePageMac(keys.macKey, pageIndex, nonce, ct);
        await raf!.writeFrom(ct);
        await raf!.writeFrom(mac);
        pageIndex++;
      }

      await for (final chunk in plainStream) {
        if (chunk.isEmpty) continue;
        var srcOffset = 0;
        while (srcOffset < chunk.length) {
          final space = pageSize - bufLen;
          final take = min(space, chunk.length - srcOffset);
          pageBuf.setRange(bufLen, bufLen + take, chunk, srcOffset);
          bufLen += take;
          srcOffset += take;
          totalPlain += take;
          if (bufLen == pageSize) {
            await flushPage(pageBuf, pageSize);
            bufLen = 0;
          }
        }
      }

      if (!checkedSqliteMagic && bufLen > 0) {
        checkMagicPrefix(pageBuf, bufLen);
      }
      if (!checkedSqliteMagic) {
        throw const FormatException('Decoded stream is empty / invalid SQLite database');
      }
      if (bufLen > 0) {
        await flushPage(pageBuf, bufLen);
      }

      final prefix = _buildHeaderPrefix(
        headerMagic: magic,
        pageSize: pageSize,
        plainSize: totalPlain,
        salt: salt,
      );
      final hdrMac = computeHeaderMac(keys.macKey, prefix);
      await raf.setPosition(0);
      await raf.writeFrom(prefix);
      await raf.writeFrom(hdrMac);
      await raf.flush();
      await raf.close();
      raf = null;

      if (await targetFile.exists()) {
        await targetFile.delete();
      }
      await partFile.rename(targetPath);
    } catch (e) {
      try {
        await raf?.close();
      } catch (_) {}
      try {
        if (await partFile.exists()) {
          await partFile.delete();
        }
      } catch (_) {}
      rethrow;
    }
  }

  static Future<void> writeEncryptedFromBytes(
    Uint8List plainBytes,
    String targetPath,
    Uint8List masterKey, {
    int pageSize = defaultPageSize,
    bool useLegacyV1 = false,
  }) {
    return writeEncryptedFromStream(
      Stream<List<int>>.value(plainBytes),
      targetPath,
      masterKey,
      pageSize: pageSize,
      useLegacyV1: useLegacyV1,
    );
  }

  static Future<void> encryptAndShredPlaintextFile(
    File plainFile,
    String targetPath,
    Uint8List masterKey,
  ) async {
    try {
      await writeEncryptedFromStream(
        plainFile.openRead(),
        targetPath,
        masterKey,
      );
    } finally {
      try {
        if (plainFile.existsSync()) {
          final len = plainFile.lengthSync();
          if (len > 0) {
            final raf = plainFile.openSync(mode: FileMode.writeOnlyAppend);
            raf.setPositionSync(0);
            raf.writeFromSync(Uint8List(min(len, 65536)));
            raf.closeSync();
          }
          plainFile.deleteSync();
        }
      } catch (_) {}
    }
  }
}

/// Custom SQLite VFS (`fensy_enc_vfs`) reading encrypted `FSVP2` / `FSVP1`
/// vault containers transparently on demand without writing plaintext SQLite
/// to disk. Opening verifies only the 84-byte header MAC (~1ms) while caching
/// verified decrypted chunks/pages in RAM.
final class FensyEncryptedDbVfs extends BaseVirtualFileSystem {
  /// Unique per-isolate VFS name so background SQLite worker isolates never
  /// overwrite the main isolate's FFI callbacks in SQLite's global C registry.
  static final String vfsName =
      'fensy_enc_${Isolate.current.hashCode.toRadixString(36)}_${Random().nextInt(1 << 24).toRadixString(36)}';
  static const int _sqliteIocapImmutable = 0x00002000;
  static FensyEncryptedDbVfs? _instance;

  Uint8List _masterKey;
  Uint8List? _legacyMasterKey;

  FensyEncryptedDbVfs._(this._masterKey, this._legacyMasterKey)
      : super(name: vfsName);

  static FensyEncryptedDbVfs ensureRegistered(
    Uint8List masterKey, {
    Uint8List? legacyMasterKey,
  }) {
    final legacyCopy =
        legacyMasterKey != null ? Uint8List.fromList(legacyMasterKey) : null;
    if (_instance == null) {
      final inst = FensyEncryptedDbVfs._(
        Uint8List.fromList(masterKey),
        legacyCopy,
      );
      sqlite3.registerVirtualFileSystem(inst);
      _instance = inst;
      return inst;
    }
    _instance!._masterKey = Uint8List.fromList(masterKey);
    if (legacyCopy != null) {
      _instance!._legacyMasterKey = legacyCopy;
    }
    return _instance!;
  }

  @override
  int xAccess(String path, int flags) {
    if (path.endsWith('-journal') ||
        path.endsWith('-wal') ||
        path.endsWith('-shm')) {
      return 0;
    }
    return File(path).existsSync() ? 1 : 0;
  }

  @override
  void xDelete(String path, int syncDir) {
    throw const VfsException(SqlError.SQLITE_READONLY);
  }

  @override
  String xFullPathName(String path) => p.normalize(path);

  @override
  void xSleep(Duration duration) {}

  @override
  XOpenResult xOpen(Sqlite3Filename path, int flags) {
    final targetPath = path.path;
    if (targetPath == null ||
        targetPath.isEmpty ||
        targetPath.endsWith('-journal') ||
        targetPath.endsWith('-wal') ||
        targetPath.endsWith('-shm')) {
      throw const VfsException(SqlError.SQLITE_CANTOPEN);
    }
    if ((flags & SqlFlag.SQLITE_OPEN_READWRITE) != 0 ||
        (flags & SqlFlag.SQLITE_OPEN_CREATE) != 0) {
      if (!File(targetPath).existsSync()) {
        throw const VfsException(SqlError.SQLITE_CANTOPEN);
      }
    }

    final f = File(targetPath);
    if (!f.existsSync()) {
      throw const VfsException(SqlError.SQLITE_CANTOPEN);
    }

    final raf = f.openSync(mode: FileMode.read);
    try {
      final header = raf.readSync(Fsvp1Storage.headerSize);
      if (header.length < Fsvp1Storage.headerSize) {
        throw const VfsException(SqlError.SQLITE_NOTADB);
      }

      final isV2 = Fsvp1Storage._matchesMagic(header, Fsvp1Storage.magicV2);
      final isV1 = !isV2 && Fsvp1Storage._matchesMagic(header, Fsvp1Storage.magic);
      if (!isV1 && !isV2) {
        throw const VfsException(SqlError.SQLITE_NOTADB);
      }

      final bd = ByteData.sublistView(header);
      final blockSize = bd.getUint32(8, Endian.little);
      final plainLo = bd.getUint32(12, Endian.little);
      final plainHi = bd.getUint32(16, Endian.little);
      final plainSize = plainLo + (plainHi * 0x100000000);
      final salt = Uint8List.sublistView(header, 20, 52);
      final storedMac = Uint8List.sublistView(header, 52, 84);
      final headerPrefix = Uint8List.sublistView(header, 0, 52);

      if (blockSize <= 0 || blockSize > (1 << 20) || plainSize <= 0) {
        throw const VfsException(SqlError.SQLITE_CORRUPT);
      }

      if (isV2) {
        if ((blockSize & 63) != 0) {
          throw const VfsException(SqlError.SQLITE_CORRUPT);
        }
        var keys = Fsvp1Storage.deriveFileKeysV2(_masterKey, salt);
        var expectedMac = Fsvp1Storage.computeHeaderMacV2(
          keys.macKey,
          headerPrefix,
        );
        if (!HkdfSha256Sync.constantTimeEquals(storedMac, expectedMac)) {
          final legacyKey = _legacyMasterKey;
          var legacyOk = false;
          if (legacyKey != null) {
            final legacyKeys = Fsvp1Storage.deriveFileKeysV2(legacyKey, salt);
            final legacyMac = Fsvp1Storage.computeHeaderMacV2(
              legacyKeys.macKey,
              headerPrefix,
            );
            if (HkdfSha256Sync.constantTimeEquals(storedMac, legacyMac)) {
              keys = legacyKeys;
              legacyOk = true;
            }
          }
          if (!legacyOk) {
            throw const VfsException(SqlError.SQLITE_CORRUPT);
          }
        }
        return (
          outFlags: SqlFlag.SQLITE_OPEN_READONLY,
          file: _StreamFsvp2VfsFile(
            raf: raf,
            chunkSize: blockSize,
            plainSize: plainSize,
            encKey: keys.encKey,
            macKey: keys.macKey,
            fileNonce: Fsvp1Storage._fileNonce(salt),
          ),
        );
      }

      // Legacy FSVP1 path (instant lazy open + verified hot RAM page cache)
      var keys = Fsvp1Storage.deriveFileKeys(_masterKey, salt);
      var expectedMac = Fsvp1Storage.computeHeaderMac(
        keys.macKey,
        headerPrefix,
      );
      if (!HkdfSha256Sync.constantTimeEquals(storedMac, expectedMac)) {
        final legacyKey = _legacyMasterKey;
        var legacyOk = false;
        if (legacyKey != null) {
          final legacyKeys = Fsvp1Storage.deriveFileKeys(legacyKey, salt);
          final legacyMac = Fsvp1Storage.computeHeaderMac(
            legacyKeys.macKey,
            headerPrefix,
          );
          if (HkdfSha256Sync.constantTimeEquals(storedMac, legacyMac)) {
            keys = legacyKeys;
            legacyOk = true;
          }
        }
        if (!legacyOk) {
          throw const VfsException(SqlError.SQLITE_CORRUPT);
        }
      }

      return (
        outFlags: SqlFlag.SQLITE_OPEN_READONLY,
        file: _EncryptedVfsFile(
          raf: raf,
          pageSize: blockSize,
          plainSize: plainSize,
          encKey: keys.encKey,
          macKey: keys.macKey,
        ),
      );
    } catch (e) {
      try {
        raf.closeSync();
      } catch (_) {}
      if (e is VfsException) rethrow;
      throw const VfsException(SqlError.SQLITE_CANTOPEN);
    }
  }
}

class _StreamFsvp2VfsFile extends BaseVfsFile {
  // Cap hot cache to 24 MiB/DB on Android vs 64 MiB on desktop.
  static final int _maxCachedChunks = Platform.isAndroid ? 384 : 1024;

  final RandomAccessFile raf;
  final int chunkSize;
  final int plainSize;
  final Uint8List encKey;
  final Uint8List macKey;
  final Uint8List fileNonce;
  final LinkedHashMap<int, Uint8List> _cache = LinkedHashMap<int, Uint8List>();
  int _lockMode = SqlFileLockingLevels.SQLITE_LOCK_NONE;

  _StreamFsvp2VfsFile({
    required this.raf,
    required this.chunkSize,
    required this.plainSize,
    required this.encKey,
    required this.macKey,
    required this.fileNonce,
  });

  @override
  int get xDeviceCharacteristics => FensyEncryptedDbVfs._sqliteIocapImmutable;

  @override
  int xFileSize() => plainSize;

  @override
  void xClose() {
    _cache.clear();
    raf.closeSync();
  }

  @override
  int xCheckReservedLock() =>
      _lockMode >= SqlFileLockingLevels.SQLITE_LOCK_RESERVED ? 1 : 0;

  @override
  void xLock(int mode) {
    _lockMode = mode;
  }

  @override
  void xUnlock(int mode) {
    _lockMode = mode;
  }

  @override
  void xSync(int flags) {}

  @override
  void xTruncate(int size) {
    throw const VfsException(SqlError.SQLITE_READONLY);
  }

  @override
  void xWrite(Uint8List buffer, int fileOffset) {
    throw const VfsException(SqlError.SQLITE_READONLY);
  }

  Uint8List _getChunk(int chunkIdx) {
    final cached = _cache.remove(chunkIdx);
    if (cached != null) {
      _cache[chunkIdx] = cached;
      return cached;
    }
    final byteOffset = chunkIdx * chunkSize;
    final remaining = plainSize - byteOffset;
    if (remaining <= 0) {
      throw const VfsException(SqlExtendedError.SQLITE_IOERR_SHORT_READ);
    }
    final expectedPlainLen = min(chunkSize, remaining);
    final stride = chunkSize + Fsvp1Storage.macSize;
    final diskOffset = Fsvp1Storage.headerSize + chunkIdx * stride;
    raf.setPositionSync(diskOffset);
    final wantDisk = expectedPlainLen + Fsvp1Storage.macSize;
    final raw = raf.readSync(wantDisk);
    if (raw.length < wantDisk) {
      throw const VfsException(SqlError.SQLITE_CORRUPT);
    }
    final ctView = Uint8List.sublistView(raw, 0, expectedPlainLen);
    final storedMac = Uint8List.sublistView(raw, expectedPlainLen, wantDisk);
    final expectedMac = Fsvp1Storage.computeChunkMacV2(macKey, chunkIdx, ctView);
    if (!HkdfSha256Sync.constantTimeEquals(storedMac, expectedMac)) {
      throw const VfsException(SqlError.SQLITE_CORRUPT);
    }
    final plain = Uint8List.fromList(ctView);
    final startCtr = 1 + (chunkIdx * (chunkSize ~/ 64));
    ChaCha20Sync.xorInPlace(
      key: encKey,
      nonce: fileNonce,
      buffer: plain,
      initialCounter: startCtr,
      rounds: 8,
    );
    _cache[chunkIdx] = plain;
    while (_cache.length > _maxCachedChunks) {
      _cache.remove(_cache.keys.first);
    }
    return plain;
  }

  @override
  int readInto(Uint8List buffer, int offset) {
    if (offset < 0 || offset >= plainSize || buffer.isEmpty) {
      return 0;
    }
    final toRead = min(buffer.length, plainSize - offset);
    var written = 0;
    while (written < toRead) {
      final curPos = offset + written;
      final chunkIdx = curPos ~/ chunkSize;
      final inChunk = curPos % chunkSize;
      final chunk = _getChunk(chunkIdx);
      final avail = chunk.length - inChunk;
      final copyLen = min(avail, toRead - written);
      buffer.setRange(written, written + copyLen, chunk, inChunk);
      written += copyLen;
    }
    return written;
  }
}

class _EncryptedVfsFile extends BaseVfsFile {
  // Cap hot cache to 24 MiB/DB on Android vs 32 MiB on desktop.
  static final int _maxCachedPages = Platform.isAndroid ? 1536 : 2048;

  final RandomAccessFile raf;
  final int pageSize;
  final int plainSize;
  final Uint8List encKey;
  final Uint8List macKey;
  final LinkedHashMap<int, Uint8List> _cache = LinkedHashMap<int, Uint8List>();

  int _lockMode = SqlFileLockingLevels.SQLITE_LOCK_NONE;

  _EncryptedVfsFile({
    required this.raf,
    required this.pageSize,
    required this.plainSize,
    required this.encKey,
    required this.macKey,
  });

  @override
  int get xDeviceCharacteristics => FensyEncryptedDbVfs._sqliteIocapImmutable;

  @override
  int xFileSize() => plainSize;

  @override
  void xClose() {
    _cache.clear();
    raf.closeSync();
  }

  @override
  int xCheckReservedLock() =>
      _lockMode >= SqlFileLockingLevels.SQLITE_LOCK_RESERVED ? 1 : 0;

  @override
  void xLock(int mode) {
    _lockMode = mode;
  }

  @override
  void xUnlock(int mode) {
    _lockMode = mode;
  }

  @override
  void xSync(int flags) {}

  @override
  void xTruncate(int size) {
    throw const VfsException(SqlError.SQLITE_READONLY);
  }

  @override
  void xWrite(Uint8List buffer, int fileOffset) {
    throw const VfsException(SqlError.SQLITE_READONLY);
  }

  Uint8List _getPage(int pageIndex) {
    final cached = _cache.remove(pageIndex);
    if (cached != null) {
      _cache[pageIndex] = cached;
      return cached;
    }

    final remaining = plainSize - pageIndex * pageSize;
    if (remaining <= 0) {
      throw const VfsException(SqlExtendedError.SQLITE_IOERR_SHORT_READ);
    }
    final expectedPlainLen = min(pageSize, remaining);
    final stride = pageSize + Fsvp1Storage.macSize;
    final diskOffset = Fsvp1Storage.headerSize + pageIndex * stride;
    raf.setPositionSync(diskOffset);
    final raw = raf.readSync(expectedPlainLen + Fsvp1Storage.macSize);
    if (raw.length < expectedPlainLen + Fsvp1Storage.macSize) {
      throw const VfsException(SqlError.SQLITE_CORRUPT);
    }

    final ct = Uint8List.sublistView(raw, 0, expectedPlainLen);
    final storedMac = Uint8List.sublistView(
      raw,
      expectedPlainLen,
      expectedPlainLen + Fsvp1Storage.macSize,
    );
    final nonce = Fsvp1Storage._pageNonce(pageIndex);
    final expectedMac = Fsvp1Storage.computePageMac(macKey, pageIndex, nonce, ct);
    if (!HkdfSha256Sync.constantTimeEquals(storedMac, expectedMac)) {
      throw const VfsException(SqlError.SQLITE_CORRUPT);
    }

    final plain = ChaCha20Sync.xorBytes(
      key: encKey,
      nonce: nonce,
      input: ct,
    );
    _cache[pageIndex] = plain;
    while (_cache.length > _maxCachedPages) {
      _cache.remove(_cache.keys.first);
    }
    return plain;
  }

  @override
  int readInto(Uint8List buffer, int offset) {
    if (offset < 0 || offset >= plainSize || buffer.isEmpty) {
      return 0;
    }
    final toRead = min(buffer.length, plainSize - offset);
    var written = 0;
    while (written < toRead) {
      final curPos = offset + written;
      final pageIndex = curPos ~/ pageSize;
      final inPageOffset = curPos % pageSize;
      final page = _getPage(pageIndex);
      final avail = page.length - inPageOffset;
      final copyLen = min(avail, toRead - written);
      buffer.setRange(written, written + copyLen, page, inPageOffset);
      written += copyLen;
    }
    return written;
  }
}

/// Decrypts an `FSVDB1` wire stream received from `/api/app/db/{filename}`
/// without storing plaintext intermediates on disk.
abstract final class Fsvdb1StreamUnsealer {
  static final List<int> magic = utf8.encode('FSVDB1');

  static Future<bool> isFsvdb1File(File file) async {
    if (!await file.exists()) return false;
    try {
      final raf = await file.open(mode: FileMode.read);
      final prefix = await raf.read(6);
      await raf.close();
      if (prefix.length < 6) return false;
      for (var i = 0; i < 6; i++) {
        if (prefix[i] != magic[i]) return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<Uint8List> _readExact(RandomAccessFile raf, int count) async {
    final buf = await raf.read(count);
    if (buf.length != count) {
      throw VaultSecurityException(
        'Unexpected EOF in FSVDB1 stream (wanted $count bytes, got ${buf.length})',
      );
    }
    return buf;
  }

  static int _readU32BE(Uint8List b) =>
      ((b[0] & 0xff) << 24) |
      ((b[1] & 0xff) << 16) |
      ((b[2] & 0xff) << 8) |
      (b[3] & 0xff);

  static Uint8List _u32BE(int v) => Uint8List.fromList([
        (v >> 24) & 0xff,
        (v >> 16) & 0xff,
        (v >> 8) & 0xff,
        v & 0xff,
      ]);

  static Stream<Uint8List> unsealFileToStream({
    required File encryptedFile,
    required SealedHandshake handshake,
    required String sessionToken,
    required String expectedScope,
    String? pinnedServerSigningPubKey,
    int? nowUnixSeconds,
    void Function(String plainSha256, bool isFtp)? onVerifiedHeader,
  }) async* {
    RandomAccessFile? raf;
    try {
      raf = await encryptedFile.open(mode: FileMode.read);
      final fileMagic = await _readExact(raf, 6);
      for (var i = 0; i < 6; i++) {
        if (fileMagic[i] != magic[i]) {
          throw const VaultSecurityException('Unexpected FSVDB1 magic header');
        }
      }

      final hdrLen = _readU32BE(await _readExact(raf, 4));
      if (hdrLen <= 0 || hdrLen > 16384) {
        throw VaultSecurityException('Invalid FSVDB1 header length: $hdrLen');
      }
      final hdrBytes = await _readExact(raf, hdrLen);
      final decoded = jsonDecode(utf8.decode(hdrBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const VaultSecurityException('Invalid FSVDB1 JSON header');
      }

      final v = decoded['v']?.toString() ?? '';
      final alg = decoded['alg']?.toString() ?? '';
      final scope = decoded['scope']?.toString() ?? '';
      final chunkSize = (decoded['chunk_size'] as num?)?.toInt() ?? 0;
      final plainSize = (decoded['plain_size'] as num?)?.toInt() ?? -1;
      final plainSha = decoded['plain_sha256']?.toString() ?? '';
      final isFtp = decoded['is_ftp'] == true;
      final srvPubB64 = decoded['server_pub']?.toString() ?? '';
      final saltB64 = decoded['salt']?.toString() ?? '';
      final noncePrefixB64 = decoded['nonce_prefix']?.toString() ?? '';
      final issuedAt = (decoded['issued_at'] as num?)?.toInt() ?? 0;
      final expiresAt = (decoded['expires_at'] as num?)?.toInt() ?? 0;
      final signingPubB64 = decoded['signing_pub']?.toString() ?? '';
      final sigB64 = decoded['sig']?.toString() ?? '';

      if (v != 'FSVDB1' ||
          (scope != expectedScope && !(expectedScope == 'ftp' && scope == 'vault')) ||
          chunkSize <= 0 ||
          plainSize < 0) {
        throw const VaultSecurityException('FSVDB1 header metadata validation failed');
      }

      final nowSec = nowUnixSeconds ??
          (DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000);
      if (expiresAt + 60 < nowSec || issuedAt - 60 > nowSec) {
        throw const VaultSecurityException('FSVDB1 stream header expired');
      }

      final signingPubBytes = base64Decode(signingPubB64);
      if (signingPubBytes.length != 32) {
        throw const VaultSecurityException('Invalid server signing pubkey');
      }
      if (pinnedServerSigningPubKey != null &&
          pinnedServerSigningPubKey.trim().isNotEmpty) {
        final pinned = base64Decode(pinnedServerSigningPubKey.trim());
        if (!HkdfSha256Sync.constantTimeEquals(signingPubBytes, pinned)) {
          throw const VaultSecurityException('FSVDB1 signing key pinning mismatch');
        }
      }

      final transcript = '$v|$alg|$scope|$chunkSize|$plainSize|$plainSha|$isFtp|$srvPubB64|$saltB64|$noncePrefixB64|$issuedAt|$expiresAt|${handshake.clientNonceBase64}|${handshake.clientPubBase64}';
      final sigDigest = crypto_sha.sha256.convert(utf8.encode(transcript)).bytes;
      final sigBytes = base64Decode(sigB64);
      final sigOk = await Ed25519().verify(
        sigDigest,
        signature: Signature(
          sigBytes,
          publicKey: SimplePublicKey(signingPubBytes, type: KeyPairType.ed25519),
        ),
      );
      if (!sigOk) {
        throw const VaultSecurityException('FSVDB1 Ed25519 signature invalid');
      }
      onVerifiedHeader?.call(plainSha, isFtp);

      final srvPubBytes = base64Decode(srvPubB64);
      final saltBytes = base64Decode(saltB64);
      final noncePrefix = base64Decode(noncePrefixB64);
      if (srvPubBytes.length != 32 || saltBytes.length != 32 || noncePrefix.length != 8) {
        throw const VaultSecurityException('Invalid FSVDB1 key material parameters');
      }

      final sharedSecret = await X25519().sharedSecretKey(
        keyPair: handshake.keyPair,
        remotePublicKey: SimplePublicKey(srvPubBytes, type: KeyPairType.x25519),
      );
      final sharedBytes = await sharedSecret.extractBytes();
      final tokenHash = crypto_sha.sha256.convert(utf8.encode(sessionToken)).bytes;
      final ikm = <int>[...sharedBytes, ...tokenHash, ...SealedVault.appProtocolKey()];
      final info = utf8.encode('fensy-vault-db-v1|$scope|${handshake.clientNonceBase64}');
      final aeadKeyBytes = HkdfSha256Sync.derive(
        ikm: ikm,
        salt: saltBytes,
        info: info,
        length: 32,
      );
      final aeadKey = SecretKey(aeadKeyBytes);
      final aead = Chacha20.poly1305Aead();

      var chunkIndex = 0;
      var totalPlain = 0;
      var sawFinal = plainSize == 0;
      final hasher = _StreamingSha256();

      while (true) {
        final lenRaw = await raf.read(4);
        if (lenRaw.isEmpty) {
          break;
        }
        if (lenRaw.length != 4) {
          throw const VaultSecurityException('Truncated FSVDB1 chunk header');
        }
        final ctLen = _readU32BE(lenRaw);
        if (ctLen < 16 || ctLen > chunkSize + 16) {
          throw VaultSecurityException('Invalid FSVDB1 chunk length: $ctLen');
        }
        final ct = await _readExact(raf, ctLen);
        final plainExpected = ctLen - 16;
        final isFinal = (totalPlain + plainExpected) == plainSize;

        final nonce = Uint8List(12)
          ..setRange(0, 8, noncePrefix)
          ..setRange(8, 12, _u32BE(chunkIndex));
        final aad = Uint8List(5)
          ..setRange(0, 4, _u32BE(chunkIndex))
          ..[4] = isFinal ? 1 : 0;

        final cipherLen = ct.length - 16;
        final box = SecretBox(
          Uint8List.sublistView(ct, 0, cipherLen),
          nonce: nonce,
          mac: Mac(Uint8List.sublistView(ct, cipherLen)),
        );
        final List<int> plainChunk;
        try {
          plainChunk = await aead.decrypt(box, secretKey: aeadKey, aad: aad);
        } catch (e) {
          throw VaultSecurityException('FSVDB1 chunk $chunkIndex decryption failed: $e');
        }

        if (plainChunk.isNotEmpty) {
          final bytesOut = Uint8List.fromList(plainChunk);
          hasher.add(bytesOut);
          totalPlain += bytesOut.length;
          yield bytesOut;
        }

        chunkIndex++;
        if (isFinal) {
          sawFinal = true;
          final trailing = await raf.read(1);
          if (trailing.isNotEmpty) {
            throw const VaultSecurityException('Unexpected trailing bytes after final chunk');
          }
          break;
        }
      }

      if (!sawFinal || totalPlain != plainSize) {
        throw VaultSecurityException(
          'FSVDB1 truncated stream: got $totalPlain bytes want $plainSize',
        );
      }
      if (plainSha.isNotEmpty) {
        final gotSha = hasher.digestHex();
        if (gotSha.toLowerCase() != plainSha.toLowerCase()) {
          throw VaultSecurityException(
            'FSVDB1 payload SHA-256 mismatch: $gotSha vs $plainSha',
          );
        }
      }
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
    }
  }
}

class _StreamingSha256 {
  late final _DigestSink _sink = _DigestSink();
  late final ByteConversionSink _input =
      crypto_sha.sha256.startChunkedConversion(_sink);

  void add(List<int> data) => _input.add(data);

  String digestHex() {
    _input.close();
    return _sink.digest.toString().toLowerCase();
  }
}

class _DigestSink implements Sink<crypto_sha.Digest> {
  crypto_sha.Digest? _digest;
  crypto_sha.Digest get digest => _digest!;
  @override
  void add(crypto_sha.Digest data) => _digest = data;
  @override
  void close() {}
}

class EncryptedDbEntry {
  final String opaqueFilename;
  final String remoteSha256;
  final DateTime updatedAt;

  const EncryptedDbEntry({
    required this.opaqueFilename,
    required this.remoteSha256,
    required this.updatedAt,
  });

  Map<String, dynamic> toJson() => {
        'opaque_file': opaqueFilename,
        'remote_sha256': remoteSha256,
        'updated_at': updatedAt.toUtc().toIso8601String(),
      };

  factory EncryptedDbEntry.fromJson(Map<String, dynamic> json) => EncryptedDbEntry(
        opaqueFilename: json['opaque_file']?.toString() ?? '',
        remoteSha256: json['remote_sha256']?.toString() ?? '',
        updatedAt: DateTime.tryParse(json['updated_at']?.toString() ?? '') ??
            DateTime.now().toUtc(),
      );
}

/// Manages randomized local storage filenames (`<32hex>.fsv`) for encrypted FTP
/// databases so no original FTP source name ever appears in the local filesystem.
abstract final class EncryptedDbRegistry {
  static const String catalogFilename = '.vault_catalog.fsv';
  static const String _catalogLabel = 'fensy-db-registry-v1';

  static String generateOpaqueFilename() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    return '${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}.fsv';
  }

  /// All offline catalog databases are sealed in encrypted randomized
  /// `<32hex>.fsv` containers on disk so neither rooted Android nor desktop
  /// inspection can extract raw database files or source names.
  static bool isFtpSource(SourceManifest manifest, {bool serverEncrypted = false}) {
    return true;
  }

  static Future<Map<String, EncryptedDbEntry>> _readCatalog(String dbDir) async {
    final file = File(p.join(dbDir, catalogFilename));
    if (!file.existsSync()) return {};
    final raw = await LocalVaultStorage.readEncryptedFile(file, _catalogLabel);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return {};
      final out = <String, EncryptedDbEntry>{};
      for (final entry in decoded.entries) {
        if (entry.value is Map<String, dynamic>) {
          final parsed =
              EncryptedDbEntry.fromJson(entry.value as Map<String, dynamic>);
          if (parsed.opaqueFilename.isNotEmpty) {
            out[entry.key] = parsed;
          }
        }
      }
      return out;
    } catch (_) {
      return {};
    }
  }

  static Future<void> _writeCatalog(
    String dbDir,
    Map<String, EncryptedDbEntry> entries,
  ) async {
    final file = File(p.join(dbDir, catalogFilename));
    final serialized = jsonEncode(
      entries.map((k, v) => MapEntry(k, v.toJson())),
    );
    await LocalVaultStorage.writeEncryptedFile(file, _catalogLabel, serialized);
  }

  static Future<EncryptedDbEntry?> getEntry(
    String pluginId, {
    String? customDbDir,
  }) async {
    final dbDir = customDbDir ?? await AppPaths.databasesDir;
    final map = await _readCatalog(dbDir);
    return map[pluginId];
  }

  static Future<Set<String>> listTrackedOpaqueFilenames({
    String? customDbDir,
  }) async {
    final dbDir = customDbDir ?? await AppPaths.databasesDir;
    final map = await _readCatalog(dbDir);
    return map.values
        .map((e) => p.basename(e.opaqueFilename))
        .where((name) => name.isNotEmpty)
        .toSet();
  }

  static Future<String?> resolveOpaquePath(
    String pluginId, {
    String? customDbDir,
  }) async {
    final dbDir = customDbDir ?? await AppPaths.databasesDir;
    final entry = await getEntry(pluginId, customDbDir: dbDir);
    if (entry == null || entry.opaqueFilename.isEmpty) return null;
    final safeName = p.basename(entry.opaqueFilename);
    final candidate = File(p.join(dbDir, safeName));
    if (!candidate.existsSync() ||
        candidate.lengthSync() <= Fsvp1Storage.headerSize ||
        !Fsvp1Storage.isEncryptedDbFile(candidate.path)) {
      return null;
    }
    return candidate.path;
  }

  static Future<void> setEntry({
    required String pluginId,
    required String opaqueFilename,
    required String remoteSha256,
    String? customDbDir,
  }) async {
    final dbDir = customDbDir ?? await AppPaths.databasesDir;
    final map = await _readCatalog(dbDir);
    final prev = map[pluginId];
    map[pluginId] = EncryptedDbEntry(
      opaqueFilename: p.basename(opaqueFilename),
      remoteSha256: remoteSha256.toLowerCase(),
      updatedAt: DateTime.now().toUtc(),
    );
    await _writeCatalog(dbDir, map);

    if (prev != null &&
        prev.opaqueFilename.isNotEmpty &&
        prev.opaqueFilename != p.basename(opaqueFilename)) {
      final oldFile = File(p.join(dbDir, p.basename(prev.opaqueFilename)));
      try {
        if (oldFile.existsSync()) oldFile.deleteSync();
      } catch (_) {}
    }
  }

  static Future<void> removeEntry(
    String pluginId, {
    String? customDbDir,
  }) async {
    final dbDir = customDbDir ?? await AppPaths.databasesDir;
    final map = await _readCatalog(dbDir);
    final removed = map.remove(pluginId);
    await _writeCatalog(dbDir, map);
    if (removed != null && removed.opaqueFilename.isNotEmpty) {
      final f = File(p.join(dbDir, p.basename(removed.opaqueFilename)));
      try {
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }

  /// Removes any legacy plaintext `.db` or compressed files so the original FTP
  /// database name never lingers in local storage.
  static Future<void> cleanupLegacyPlaintextFiles(
    String dbDir,
    String pluginId,
    String? configuredFilename,
  ) async {
    final names = <String>{
      '$pluginId.db',
      '$pluginId.db.gz',
      '$pluginId.db.zst',
      '$pluginId.db-wal',
      '$pluginId.db-shm',
      '$pluginId.db-journal',
      if (configuredFilename != null && configuredFilename.isNotEmpty) ...[
        p.basename(configuredFilename),
        '${p.basename(configuredFilename)}.gz',
        '${p.basename(configuredFilename)}.zst',
        '${p.basename(configuredFilename)}-wal',
        '${p.basename(configuredFilename)}-shm',
        '${p.basename(configuredFilename)}-journal',
        '${p.basename(configuredFilename)}.part',
        '${p.basename(configuredFilename)}.tmp',
      ],
    };
    for (final name in names) {
      final f = File(p.join(dbDir, name));
      if (f.existsSync()) {
        try {
          f.deleteSync();
        } catch (e) {
          AppLogger.warn('Vault', 'Could not remove legacy file $name: $e');
        }
      }
    }
  }
}
