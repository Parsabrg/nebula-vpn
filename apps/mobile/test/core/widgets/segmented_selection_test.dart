import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/theme/color_tokens.dart';
import 'package:nebula_mobile/core/theme/look.dart';
import 'package:nebula_mobile/core/theme/nebula_theme.dart';
import 'package:nebula_mobile/core/widgets/nebula/nebula_controls.dart';

/// Which option is chosen has to be visible in every look: on light Liquid
/// glass it was white on white.
void main() {
  for (final NebulaLook look in NebulaLook.values) {
    for (final Brightness brightness in Brightness.values) {
      testWidgets('${look.name} ${brightness.name} shows the chosen option', (
        WidgetTester tester,
      ) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: NebulaTheme.resolve(
              brightness,
              AppearanceChoice(look: look),
            ),
            home: Scaffold(
              body: NebulaSegmented<int>(
                segments: const <(int, String, IconData?)>[
                  (0, 'One', null),
                  (1, 'Two', null),
                ],
                selected: 1,
                onChanged: (_) {},
              ),
            ),
          ),
        );
        final NebulaPalette p = tester
            .element(find.byType(NebulaSegmented<int>))
            .palette;
        final Color track = Color.alphaBlend(switch (look) {
          NebulaLook.soft => p.subtle,
          NebulaLook.glass => p.surface,
          _ => Colors.transparent,
        }, p.canvas);
        Color fill(String label) => Color.alphaBlend(
          (tester
                      .widget<DecoratedBox>(
                        find
                            .ancestor(
                              of: find.text(label),
                              matching: find.byType(DecoratedBox),
                            )
                            .first,
                      )
                      .decoration
                  as BoxDecoration)
              .color!,
          track,
        );
        final double a = fill('One').computeLuminance();
        final double b = fill('Two').computeLuminance();
        final double ratio =
            ((a > b ? a : b) + 0.05) / ((a > b ? b : a) + 0.05);
        expect(ratio, greaterThan(1.08));
      });
    }
  }
}
