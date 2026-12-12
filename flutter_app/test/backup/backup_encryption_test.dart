@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:relationship_manager/backup/backup_encryption.dart';
import 'package:relationship_manager/backup/backup_exceptions.dart';

void main() {
  const password = 'fresh backup password';
  const segmentBytes = 128 * 1024;
  const headerBytes = 39;
  const encryptedSegmentBytes = segmentBytes + 16;

  test('decrypts an independent PBKDF2 and ChaCha20-Poly1305 vector', () async {
    // Python cryptography using salt bytes 0–31, a final segment nonce,
    // and the complete v1 file header as associated data.
    final bytes = base64.decode(
      'Q09OQktQAQABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f'
      'zWruGkSe0YFS+QAXTOQ23jp9jFd7QtsIUtUHt0mJ0VhILLEC3BAb',
    );
    final source = InputMemoryStream(bytes);
    final encryption = await BackupEncryption.unlock(password, source);
    await encryption.verify(source);
    expect(
      utf8.decode(encryption.wrapInput(source).toUint8List()),
      'Con backup known answer',
    );
  });

  Future<Uint8List> encrypt(Uint8List data) async {
    final target = OutputMemoryStream();
    final encryption = await BackupEncryption.create(password);
    final wrapped = encryption.wrapOutput(target);
    wrapped.writeStream(InputMemoryStream(data));
    await wrapped.close();
    return target.getBytes();
  }

  test(
    'encrypted backup supports seeking and authenticates a full final boundary',
    () async {
      final data = Uint8List.fromList(
        List.generate(segmentBytes * 2, (i) => i % 251),
      );
      final encrypted = await encrypt(data);
      expect(encrypted.length, headerBytes + 2 * encryptedSegmentBytes + 16);
      final source = InputMemoryStream(encrypted);
      expect(BackupEncryption.matches(source), isTrue);
      expect(BackupEncryption.matches(InputMemoryStream(data)), isFalse);
      final encryption = await BackupEncryption.unlock(password, source);
      await encryption.verify(source);
      final output = encryption.wrapInput(source);
      expect(output.totalLength, data.length);
      output.position = segmentBytes - 32;
      final slice = output.readBytes(64).toUint8List();
      expect(
        slice,
        orderedEquals(data.sublist(segmentBytes - 32, segmentBytes + 32)),
      );
      output.position = data.length - 16;
      expect(
        output.toUint8List(),
        orderedEquals(data.sublist(data.length - 16)),
      );
    },
  );

  test(
    'wrong password, changed archive data and changed end fail authentication',
    () async {
      final encrypted = await encrypt(Uint8List(segmentBytes * 3 + 41));
      final source = InputMemoryStream(encrypted);
      final encryption = await BackupEncryption.unlock(password, source);
      final rejected = throwsA(isA<BackupPasswordException>());
      await expectLater(
        BackupEncryption.unlock('wrong password', source),
        rejected,
      );

      final damaged = Uint8List.fromList(encrypted);
      damaged[headerBytes + encryptedSegmentBytes + 69] ^= 0x80;
      final damagedInput = InputMemoryStream(damaged);
      await expectLater(encryption.verify(damagedInput), rejected);

      final truncated = InputMemoryStream(
        Uint8List.sublistView(
          encrypted,
          0,
          headerBytes + encryptedSegmentBytes * 3,
        ),
      );
      await expectLater(
        BackupEncryption.unlock(password, truncated),
        throwsA(isA<BackupRestoreException>()),
      );

      final appended = InputMemoryStream(
        Uint8List.fromList([...encrypted, 52]),
      );
      await expectLater(BackupEncryption.unlock(password, appended), rejected);
    },
  );
}
