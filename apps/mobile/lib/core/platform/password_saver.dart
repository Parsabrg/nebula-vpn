import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../wireguard/native_tunnel_channel.dart';

/// Tells the password manager about a password the server just accepted.
///
/// On Android the app asks the credential manager directly to save or
/// update it. Leaving that to autofill was not enough: Google's autofill
/// service may answer a form without a save request (it did for this app
/// while it offered one for the same form under another app id), and then
/// a changed password is never offered. Autofill still saves on other
/// platforms, and on Android phones with no credential manager.
class PasswordSaver {
  const PasswordSaver._();

  /// Preferences key: the name the password was last saved under (what was
  /// typed at sign-in, a username or an email). Changing the password saves
  /// under the same name, so the password manager updates that entry; under
  /// another name it kept the old password and added a second entry.
  static const String usernameKey = 'password_manager_username';

  static bool? _direct;

  @visibleForTesting
  static set debugDirect(bool? value) => _direct = value;

  /// Finds out early, off the sign-in path, whether this phone can save
  /// through the credential manager. Call when a password form opens.
  static void prepare() {
    if (_direct != null || !Platform.isAndroid) {
      return;
    }
    unawaited(
      const NativeTunnelChannel().canSavePassword().then(
        (bool can) => _direct = can,
        onError: (Object _) => _direct = false,
      ),
    );
  }

  /// Call the moment the server accepts [password] for [username], while
  /// the form is still open.
  static void accepted({required String username, required String password}) {
    if (_direct != true) {
      TextInput.finishAutofillContext();
      return;
    }
    // Close autofill's session without its own save, so the person is
    // asked once.
    TextInput.finishAutofillContext(shouldSave: false);
    unawaited(
      const NativeTunnelChannel()
          .savePassword(username: username, password: password)
          .then((_) {}, onError: (Object _) {}),
    );
  }
}
