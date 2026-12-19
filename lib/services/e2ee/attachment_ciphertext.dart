import 'dart:typed_data';

import 'package:better_keep/services/e2ee/crypto_primitives.dart';
import 'package:better_keep/utils/encryption.dart';

/// Removes account encryption from a stored attachment.
///
/// The stored format has no marker: it starts with a random nonce that can look
/// like a file signature. Authentication therefore decides first, and only bytes
/// that fail it may pass through as legacy plaintext or PIN-protected content.
/// Those are returned as not [authenticated]: ciphertext of another key whose
/// nonce happens to look like a file cannot be told apart from a damaged file.
Future<({Uint8List bytes, bool authenticated})> openStoredAttachment(
  Uint8List bytes,
  Uint8List key,
) async {
  try {
    return (
      bytes: await FileEncryption.decryptBytes(bytes, key),
      authenticated: true,
    );
  } catch (_) {
    if (isBytesPasswordEncrypted(bytes) ||
        !FileEncryption.looksEncrypted(bytes)) {
      return (bytes: bytes, authenticated: false);
    }
    rethrow;
  }
}

/// Whether [bytes] are certainly still encrypted with [key]. Unlike a signature
/// check this is proof: a real image, recording or PIN file cannot pass.
Future<bool> isSealedWith(Uint8List bytes, Uint8List key) async {
  try {
    await FileEncryption.decryptBytes(bytes, key);
    return true;
  } catch (_) {
    return false;
  }
}
