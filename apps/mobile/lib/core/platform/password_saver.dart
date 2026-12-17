/// Saving passwords is left to autofill (AutofillGroup plus
/// TextInput.finishAutofillContext): it saves to the account the phone fills
/// from, and asks only when the password is new or changed. The credential
/// manager was tried and dropped: on a phone with two Google accounts it
/// saved to one while autofill filled from the other, so a changed password
/// never reached the sign-in screen.
class PasswordSaver {
  const PasswordSaver._();

  /// Preferences key: the name the password was last saved under (what was
  /// typed at sign-in, a username or an email). Changing the password saves
  /// under the same name, so the password manager updates that entry; under
  /// another name it kept the old password and added a second entry.
  static const String usernameKey = 'password_manager_username';
}
