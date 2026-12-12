import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:flutter/foundation.dart' show listEquals;

import '../services/encryption_kdf_native.dart'
    if (dart.library.js_interop) '../services/encryption_kdf_web.dart'
    as kdf;
import 'backup_exceptions.dart';
import 'backup_progress.dart';

/// Password-encrypted backups wrap the normal ZIP in authenticated segments.
/// The v1 header contains a marker and a random 32-byte PBKDF2 salt. As in
/// Tink streaming AEAD, each nonce carries the segment number and a
/// final-segment flag. The segment cipher is RFC 8439 ChaCha20-Poly1305.
/// An empty final segment marks an exact multiple.
/// The derived key is unique per file, and every tag authenticates the header.
class BackupEncryption {
  static const extension = 'conbackup';
  static const _magic = [67, 79, 78, 66, 75, 80]; // CONBKP
  static const _version = 1;
  static const _headerLength = 6 + 1 + 32;
  static const _segmentBytes = 128 * 1024;
  static const _tagBytes = 16;
  static const _encryptedSegmentBytes = _segmentBytes + _tagBytes;
  static const _cipher = DartChacha20.poly1305Aead();

  final Uint8List _header;
  final SecretKeyData _key;
  BackupEncryption._(this._header, this._key);

  static bool matches(InputStream source) =>
      listEquals(source.peekBytes(_magic.length).toUint8List(), _magic);

  static Future<BackupEncryption> create(String password) {
    final random = Random.secure();
    final header = Uint8List.fromList([
      ..._magic,
      _version,
      for (var i = 0; i < 32; i++) random.nextInt(256),
    ]);
    return _derive(password, header);
  }

  static Future<BackupEncryption> unlock(
    String password,
    InputStream source,
  ) async {
    final header = source.peekBytes(_headerLength).toUint8List();
    if (header.length != _headerLength || !matches(source)) {
      throw BackupFormatException('Incomplete encrypted backup header.');
    }
    final version = header[_magic.length];
    if (version != _version) throw UnsupportedBackupVersionException(version);
    final encryption = await _derive(password, header);
    final reader = _EncryptedReader(encryption, source);
    // Verify both the password and the authenticated end of the file before
    // opening the ZIP. A truncated file must not masquerade as an archive.
    reader._segment(0);
    reader._segment(reader._lastIndex);
    return encryption;
  }

  static Future<BackupEncryption> _derive(
    String password,
    Uint8List header,
  ) async {
    final salt = base64.encode(header.sublist(_magic.length + 1));
    return BackupEncryption._(
      header,
      SecretKeyData(await kdf.deriveKey(password, 'backup-v1:$salt')),
    );
  }

  OutputStream wrapOutput(OutputStream target) {
    target.writeBytes(_header);
    return OutputFileStream.withFileHandle(_EncryptedWriter(this, target));
  }

  InputStream wrapInput(InputStream source) =>
      InputFileStream.withFileHandle(_EncryptedReader(this, source));

  /// Check every segment before applying data from an encrypted archive.
  /// Wrap the same stream for the ZIP parser afterwards. Re-authenticate
  /// segments as they're read so a modified input never yields plaintext.
  Future<void> verify(
    InputStream source, {
    BackupCancelCheck? isCancelled,
  }) async {
    final reader = _EncryptedReader(this, source);
    for (var i = 0; i <= reader._lastIndex; i++) {
      if (isCancelled?.call() == true) throw const BackupCancelledException();
      reader._segment(i);
      if (i % 16 == 0) await Future<void>.delayed(Duration.zero);
    }
    source.reset();
  }

  Uint8List _crypt(bool encrypt, int segment, bool last, Uint8List data) {
    final nonce = Uint8List(12)..[11] = last ? 1 : 0;
    ByteData.sublistView(nonce).setUint32(7, segment);
    if (encrypt) {
      return _cipher
          .encryptSync(data, secretKey: _key, nonce: nonce, aad: _header)
          .concatenation(nonce: false);
    }
    final end = data.length - _tagBytes;
    final box = SecretBox(
      Uint8List.sublistView(data, 0, end),
      nonce: nonce,
      mac: Mac(Uint8List.sublistView(data, end)),
    );
    try {
      return Uint8List.fromList(
        _cipher.decryptSync(box, secretKey: _key, aad: _header),
      );
    } on SecretBoxAuthenticationError {
      throw const BackupPasswordException();
    }
  }
}

class _EncryptedWriter extends AbstractFileHandle {
  final BackupEncryption encryption;
  final OutputStream target;
  final _buffer = Uint8List(BackupEncryption._segmentBytes);
  var _used = 0;
  var _index = 0;
  var _closed = false;

  _EncryptedWriter(this.encryption, this.target);

  @override
  bool get isOpen => !_closed;

  @override
  int get position => length;

  @override
  set position(int value) => throw UnsupportedError('Sequential backup writer');

  @override
  int get length => _index * _buffer.length + _used;

  @override
  void writeFromSync(List<int> buffer, [int start = 0, int? end]) {
    final limit = end ?? buffer.length;
    while (start < limit) {
      final count = min(limit - start, _buffer.length - _used);
      _buffer.setRange(_used, _used + count, buffer, start);
      _used += count;
      start += count;
      if (_used == _buffer.length) {
        if (_index == 0xffffffff) {
          throw BackupTooLargeException('Backup is too large.');
        }
        target.writeBytes(encryption._crypt(true, _index++, false, _buffer));
        _used = 0;
      }
    }
  }

  @override
  Future<void> close() async => closeSync();

  @override
  void closeSync() {
    if (_closed) return;
    _closed = true;
    target.writeBytes(
      encryption._crypt(
        true,
        _index,
        true,
        Uint8List.sublistView(_buffer, 0, _used),
      ),
    );
  }

  @override
  int readInto(Uint8List buffer, [int? length]) =>
      throw UnsupportedError('Sequential backup writer');
}

class _EncryptedReader extends AbstractFileHandle {
  final BackupEncryption encryption;
  final InputStream source;
  late final int _lastIndex;
  late final int _lastSize;
  var _cachedIndex = -1;
  Uint8List? _cachedSegment;

  _EncryptedReader(this.encryption, this.source) {
    final header = source
        .peekBytes(BackupEncryption._headerLength)
        .toUint8List();
    if (!listEquals(header, encryption._header)) {
      throw const BackupPasswordException();
    }
    final bodyLength = source.totalLength - BackupEncryption._headerLength;
    _lastIndex = bodyLength ~/ BackupEncryption._encryptedSegmentBytes;
    _lastSize =
        bodyLength % BackupEncryption._encryptedSegmentBytes -
        BackupEncryption._tagBytes;
    if (_lastSize < 0 || _lastIndex > 0xffffffff) {
      throw BackupFormatException('Invalid encrypted backup length.');
    }
  }

  @override
  var position = 0;

  @override
  bool get isOpen => true;

  @override
  bool open({FileAccess mode = FileAccess.read}) => source.open();

  @override
  int get length => _lastIndex * BackupEncryption._segmentBytes + _lastSize;

  Uint8List _segment(int index) {
    if (index == _cachedIndex) return _cachedSegment!;
    final last = index == _lastIndex;
    final start =
        BackupEncryption._headerLength +
        index * BackupEncryption._encryptedSegmentBytes;
    final size = last
        ? _lastSize + BackupEncryption._tagBytes
        : BackupEncryption._encryptedSegmentBytes;
    final data = source.subset(position: start, length: size).toUint8List();
    if (data.length != size) {
      throw BackupFormatException('Incomplete backup segment.');
    }
    final plaintext = encryption._crypt(false, index, last, data);
    _cachedIndex = index;
    return _cachedSegment = plaintext;
  }

  @override
  int readInto(Uint8List buffer, [int? count]) {
    final requested = min(count ?? buffer.length, length - position);
    var written = 0;
    while (written < requested) {
      final index = position ~/ BackupEncryption._segmentBytes;
      final offset = position % BackupEncryption._segmentBytes;
      final segment = _segment(index);
      final take = min(requested - written, segment.length - offset);
      buffer.setRange(written, written + take, segment, offset);
      written += take;
      position += take;
    }
    return written;
  }

  @override
  Future<void> close() => source.close();

  @override
  void closeSync() => source.closeSync();

  @override
  void writeFromSync(List<int> buffer, [int start = 0, int? end]) =>
      throw UnsupportedError('Read-only backup');
}
