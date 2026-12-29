import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../storage/storage_providers.dart';

/// Connections the person keeps at the top of their list, by code. A code is
/// made from what a link connects to, so it outlives a subscription's
/// refresh, and one no longer listed does no harm.
final keptOnTopProvider = NotifierProvider<KeptOnTop, Set<String>>(
  KeptOnTop.new,
);

class KeptOnTop extends Notifier<Set<String>> {
  static const String _key = 'nebula.kept_on_top';

  @override
  Set<String> build() =>
      ref.watch(sharedPreferencesProvider).getStringList(_key)?.toSet() ??
      const <String>{};

  Future<void> toggle(String code) async {
    state = state.contains(code)
        ? state.difference(<String>{code})
        : <String>{...state, code};
    await ref
        .read(sharedPreferencesProvider)
        .setStringList(_key, state.toList());
  }
}
