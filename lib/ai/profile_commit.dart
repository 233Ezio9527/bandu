import 'dart:math';

import 'key_vault.dart';
import 'models.dart';
import 'repository.dart';

final _random = Random.secure();
String _newSlot() =>
    'credential_${List.generate(16, (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';

/// Publish configuration only after its new immutable encrypted slot is ready.
/// The old slot is deliberately retained, including after success: cleanup is
/// never allowed to weaken crash consistency or an unrelated profile's key.
Future<ApiProfile> commitApiProfile(
  AiRepository repository,
  KeyVault vault,
  ApiProfile profile, {
  required ApiProfile? expected,
  String newKey = '',
  bool Function()? permitted,
}) async {
  profile.validate();
  void guard() {
    if (permitted != null && !permitted()) {
      throw StateError('接口保存已取消，请重新打开后保存');
    }
  }

  guard();
  String? staged;
  try {
    var candidate = profile;
    if (newKey.trim().isNotEmpty) {
      for (var attempt = 0; attempt < 5; attempt++) {
        final slot = _newSlot();
        if (slot == profile.id || slot == expected?.credentialStorageId) {
          continue;
        }
        if (vault is NewCredentialVault) {
          try {
            await (vault as NewCredentialVault).writeNew(slot, newKey);
          } on CredentialSlotExists {
            continue;
          }
          staged = slot;
        } else {
          // Custom vaults retain their interface. Random slot identity and a
          // nonexistence check avoid overwriting an existing custom entry.
          if (await vault.read(slot) != null) continue;
          staged = slot;
          await vault.write(slot, newKey);
        }
        break;
      }
      if (staged == null) throw StateError('无法分配安全密钥存储，请重试');
      candidate = ApiProfile.fromJson({
        ...profile.toJson(),
        'credentialRef': staged,
      });
    } else {
      if (expected == null || profile.credentialRef != expected.credentialRef) {
        throw StateError('请填写 API 密钥');
      }
      final credential = await captureCredential(
        vault,
        expected.credentialStorageId,
      );
      if (credential.key?.trim().isNotEmpty != true) {
        throw StateError('请填写 API 密钥');
      }
    }
    guard();
    await repository.saveProfileIfCurrent(
      candidate,
      expected: expected,
      checkAllowed: guard,
    );
    return candidate;
  } catch (_) {
    if (staged != null) await _deleteUnreferenced(repository, vault, staged);
    rethrow;
  }
}

Future<void> _deleteUnreferenced(
  AiRepository repository,
  KeyVault vault,
  String slot,
) async {
  try {
    // Rollback cleanup must also work on a read-only database. This slot was
    // created by this save and was never exposed to another publisher.
    if ((await repository.profiles()).any(
      (p) => p.credentialStorageId == slot,
    )) {
      return;
    }
    await vault.delete(slot);
  } catch (_) {
    // An uncertain DB outcome or failed cleanup retains a safe encrypted orphan.
  }
}

Future<void> _deleteSlotIfUnreferenced(
  AiRepository repository,
  KeyVault vault,
  String slot,
) async {
  await repository.store.transaction(() async {
    if ((await repository.profiles()).any(
      (p) => p.credentialStorageId == slot,
    )) {
      return;
    }
    // Keep the reference check and deletion serialized with profile publication.
    await vault.delete(slot);
  });
}

/// Delete metadata first. A failed transaction must leave the old key usable.
/// Returns false only when encrypted storage cleanup could not be confirmed.
Future<bool> deleteApiProfile(
  AiRepository repository,
  KeyVault vault,
  ApiProfile expected,
) async {
  await repository.deleteProfileIfCurrent(expected);
  try {
    await _deleteSlotIfUnreferenced(
      repository,
      vault,
      expected.credentialStorageId,
    );
    return true;
  } catch (_) {
    return false;
  }
}
