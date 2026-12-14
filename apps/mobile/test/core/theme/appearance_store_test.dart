import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/storage/appearance_store.dart';
import 'package:nebula_mobile/core/theme/look.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
    'a colour from the wheel survives a restart; a preset clears it',
    () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final SharedPreferencesAppearanceStore store =
          SharedPreferencesAppearanceStore(
            await SharedPreferences.getInstance(),
          );
      // The baseline: violet (the new layout's default accent).
      expect(store.read().accent, NebulaAccent.violet);
      expect(store.read().customAccent, isNull);

      await store.write(
        const AppearanceChoice(customAccent: Color(0xFF4DC9FF)),
      );
      expect(store.read().customAccent, const Color(0xFF4DC9FF));

      await store.write(const AppearanceChoice(accent: NebulaAccent.teal));
      expect(store.read().customAccent, isNull);
      expect(store.read().accent, NebulaAccent.teal);
    },
  );

  test('an install that chose blue before lime keeps blue', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'nebula.accent': 'blue',
    });
    final SharedPreferencesAppearanceStore store =
        SharedPreferencesAppearanceStore(await SharedPreferences.getInstance());
    expect(store.read().accent, NebulaAccent.blue);
  });
}
