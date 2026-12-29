import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart'
    show GlobalCupertinoLocalizations;
import 'package:flutter/foundation.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../core/auth/auth_notifier.dart';
import '../core/auth/auth_state.dart';
import '../core/free/free_mode.dart';
import '../core/pairing/app_links.dart';
import '../core/platform/app_lock.dart';
import '../core/platform/secure_screen.dart';
import '../core/routing/app_router.dart';
import '../core/routing/route_paths.dart';
import '../core/settings/locale_controller.dart';
import '../core/settings/protection_controller.dart';
import '../core/storage/protection_preference_store.dart';
import '../core/theme/appearance_controller.dart';
import '../core/theme/color_tokens.dart';
import '../core/theme/glass_performance_guard.dart';
import '../core/theme/look.dart';
import '../core/theme/nebula_theme.dart';
import '../core/theme/theme_mode_controller.dart';
import '../core/widgets/nebula/nebula_feedback.dart';
import '../features/devices/devices_controller.dart';
import '../features/devices/devices_state.dart';
import '../features/history/history_controller.dart';
import '../features/pairing/offer_pairing_link.dart';
import '../l10n/app_localizations.dart';

class NebulaApp extends ConsumerStatefulWidget {
  const NebulaApp({super.key});

  @override
  ConsumerState<NebulaApp> createState() => _NebulaAppState();
}

class _NebulaAppState extends ConsumerState<NebulaApp> {
  StreamSubscription<String>? _links;
  bool _offering = false;

  @override
  void initState() {
    super.initState();
    // After the first frame: a link that launched the app needs a screen to
    // ask on.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _links = ref.read(appLinksProvider).listen(_openLink);
      }
    });
  }

  @override
  void dispose() {
    unawaited(_links?.cancel());
    super.dispose();
  }

  /// Completes once the splash has given way to a screen that stays. A
  /// question asked over the splash goes away with it.
  Future<void> _pastSplash() async {
    final GoRouterDelegate router = ref.read(routerProvider).routerDelegate;
    bool onSplash() =>
        router.currentConfiguration.isEmpty ||
        router.currentConfiguration.uri.path == RoutePaths.splash;
    if (!onSplash()) {
      return;
    }
    final Completer<void> left = Completer<void>();
    void check() {
      if (!onSplash() && !left.isCompleted) {
        left.complete();
      }
    }

    router.addListener(check);
    await left.future;
    router.removeListener(check);
    // The new screen is up from the next frame.
    await WidgetsBinding.instance.endOfFrame;
  }

  Future<void> _openLink(String link) async {
    // One question at a time: a page opening many links asks once.
    if (_offering) {
      return;
    }
    _offering = true;
    try {
      await _pastSplash();
      if (!mounted) {
        return;
      }
      final BuildContext? screen = ref
          .read(routerProvider)
          .routerDelegate
          .navigatorKey
          .currentContext;
      if (screen == null || !screen.mounted) {
        return;
      }
      if (await offerPairingLink(screen, ref, link) && mounted) {
        ref.read(routerProvider).go(RoutePaths.signIn);
      }
    } finally {
      _offering = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeMode themeMode = ref.watch(themeModeProvider);
    final AppearanceChoice appearance = ref.watch(appearanceProvider);
    final bool hidden = ref.watch(
      protectionControllerProvider.select(
        // Locked, but readable in the recent apps, would be no lock.
        (ProtectionPreferences p) => p.hideFromScreenshots || p.appLock,
      ),
    );
    final bool lock = ref.watch(
      protectionControllerProvider.select(
        (ProtectionPreferences p) => p.appLock,
      ),
    );
    // Solid panels on a device too slow for see-through ones.
    ref.watch(glassPerformanceGuardProvider);
    // Changed on some page of Settings; the Connect page offers to reconnect.
    ref.listen<bool>(
      devicesControllerProvider.select((DevicesState s) => s.settingsWait),
      (_, bool waits) {
        final BuildContext? screen = ref
            .read(routerProvider)
            .routerDelegate
            .navigatorKey
            .currentContext;
        if (waits && screen != null) {
          showNebulaSnackbar(screen, AppText.of(screen).settingsWait);
        }
      },
    );
    // The connection history follows from here, whatever screen is open. Only
    // kept alive: what it writes does not rebuild the app.
    ref.listen(historyProvider, (_, _) {});
    // The session ended: password changed elsewhere, revoked by an admin, the
    // account disabled. Its tunnel must not stay up behind the sign-in
    // screen. Listened to here, the one widget always there: Home is not when
    // the app starts with a session that is over, and its listeners pause
    // while another page covers it.
    ref.listen<AuthState>(authNotifierProvider, (_, AuthState now) {
      // With no server there is no session to lose.
      if ((now is AuthSessionExpired || now is AuthUnauthenticated) &&
          !ref.read(freeModeProvider)) {
        unawaited(
          ref.read(devicesControllerProvider.notifier).endAfterSessionLost(),
        );
      }
    });

    return MaterialApp.router(
      debugShowCheckedModeBanner: false,
      // Not localised. This is the task-switcher label and the name on the
      // launcher icon, and somebody looking for the app looks for this word
      // whatever language they read.
      title: 'Nebula VPN',
      theme: NebulaTheme.resolve(Brightness.light, appearance),
      darkTheme: NebulaTheme.resolve(Brightness.dark, appearance),
      // Liquid glass draws its background once, behind every screen.
      builder: (BuildContext context, Widget? child) => SecureScreen(
        on: hidden,
        child: AppLock(
          on: lock && defaultTargetPlatform == TargetPlatform.android,
          child: GlassBackdrop(child: child ?? const SizedBox.shrink()),
        ),
      ),
      themeMode: themeMode,
      // Null follows the device, which is what almost everybody wants. Only a
      // deliberate choice in Settings overrides it.
      locale: ref.watch(appLocaleProvider),
      supportedLocales: AppText.supportedLocales,
      // English for a device language the app does not ship. Flutter's own
      // fallback is the first supported locale, which is Arabic.
      localeListResolutionCallback: (
        List<Locale>? preferred,
        Iterable<Locale> supported,
      ) => resolveAppLocale(preferred, supported),
      // The Material and Widgets delegates are what give each language its
      // own date formats and text selection handles, and Persian and Arabic
      // -- the one that shows immediately -- a right-to-left layout.
      localizationsDelegates: const <LocalizationsDelegate<Object>>[
        AppText.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      routerConfig: ref.watch(routerProvider),
    );
  }
}
