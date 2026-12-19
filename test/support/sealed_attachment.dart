import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

const fileLikeNoncePrefixes = <String, List<int>>{
  'JSON array': [0x5B, 0x32],
  'JSON object': [0x7B, 0x22],
  'MP3': [0xFF, 0xFB],
  'JPEG': [0xFF, 0xD8, 0xFF],
  'PNG': [0x89, 0x50, 0x4E, 0x47],
  'PIN header': [0x45, 0x4E, 0x43, 0x50],
};

Future<Uint8List> sealAttachment(
  List<int> plaintext, {
  required List<int> key,
  required List<int> noncePrefix,
}) async {
  final box = await Xchacha20.poly1305Aead().encrypt(
    plaintext,
    secretKey: SecretKey(key),
    nonce: [...noncePrefix, ...List.filled(24 - noncePrefix.length, 0xFF)],
  );
  return Uint8List.fromList(box.concatenation());
}
