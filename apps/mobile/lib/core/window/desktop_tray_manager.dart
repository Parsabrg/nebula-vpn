import 'dart:io' show Platform, Process, ProcessException, ProcessResult;

import 'package:flutter/foundation.dart';
import 'package:tray_manager/tray_manager.dart';

/// Manages the system tray icon and context menu on Windows and Linux.
///
/// Initialised once from [main] on desktop platforms. The tray icon stays
/// visible for the lifetime of the process; closing the window hides it
/// to the tray rather than terminating the app.
class DesktopTrayManager {
  DesktopTrayManager({required this.onShowWindow, required this.onExit});

  /// Called when the user clicks the tray icon or selects "Show".
  final VoidCallback onShowWindow;

  /// Called when the user selects "Exit" from the context menu.
  final VoidCallback onExit;

  /// Called for Connect, Disconnect or Cancel. Set once the app can act on it;
  /// until then the item is disabled.
  VoidCallback? onAction;

  /// Whether this desktop shows tray icons. Windows always does; on Linux
  /// some desktops have no tray, and a window hidden there would look lost.
  static Future<bool> available() async {
    if (Platform.isWindows) return true;
    if (!Platform.isLinux) return false;
    try {
      final ProcessResult answer = await Process.run('gdbus', const <String>[
        'call',
        '--session',
        '--timeout=2',
        '--dest=org.kde.StatusNotifierWatcher',
        '--object-path=/StatusNotifierWatcher',
        '--method=org.freedesktop.DBus.Properties.Get',
        'org.kde.StatusNotifierWatcher',
        'IsStatusNotifierHostRegistered',
      ]);
      return answer.exitCode == 0 && '${answer.stdout}'.contains('true');
    } on ProcessException {
      return false;
    }
  }

  // Held for as long as the icon should show: a collected wrapper releases
  // its native handle, and that removes the icon.
  TrayIcon? _icon;

  /// Sets up the tray icon and context menu. Safe to call on non-desktop
  /// platforms — it returns immediately.
  Future<void> init() async {
    if (!Platform.isWindows && !Platform.isLinux) return;
    if (_icon != null) return;
    final TrayIcon? icon = TrayIcon.create();
    final Menu? menu = Menu.create();
    if (icon == null || menu == null) return;
    _icon = icon;
    _menu = menu;

    icon.icon = ImageAsset.fromAsset('assets/app_icon.ico');
    icon.setTooltip('Nebula VPN');
    // English until [setLabels] gives the app's language.
    _status = _addItem(menu, 'Nebula VPN', () {})?..isEnabled = false;
    _action = _addItem(menu, 'Connect', () => onAction?.call())
      ?..isEnabled = false;
    menu.addSeparator();
    _open = _addItem(menu, 'Open Nebula VPN', onShowWindow);
    _quit = _addItem(menu, 'Quit Nebula VPN', onExit);
    icon.setContextMenu(menu);
    icon.setContextMenuTrigger(ContextMenuTrigger.rightClicked);
    icon.addListener((TrayIconEvent event) {
      if (event is TrayIconClickedEvent) onShowWindow();
    });
    icon.setVisible(true);
  }

  // Held like the icon: a collected menu releases its native handle too.
  Menu? _menu;

  // Held like the icon, so the labels can change with the app's language.
  MenuItem? _status;
  MenuItem? _action;
  MenuItem? _open;
  MenuItem? _quit;

  /// The menu in the language the app shows.
  void setLabels({required String open, required String quit}) {
    _open?.label = open;
    _quit?.label = quit;
  }

  /// The connection's state and the one action for it.
  void setConnection({
    required String status,
    required String action,
    required bool enabled,
  }) {
    _icon?.setTooltip('Nebula VPN · $status');
    _status?.label = status;
    _action?.label = action;
    _action?.isEnabled = enabled && onAction != null;
  }

  static MenuItem? _addItem(Menu menu, String label, VoidCallback onClick) {
    final MenuItem? item = MenuItem.createWithLabelAndType(
      label,
      MenuItemType.normal,
    );
    if (item == null) return null;
    item.addListener((MenuEvent event) {
      if (event is MenuItemClickedEvent) onClick();
    });
    menu.addItem(item);
    return item;
  }

  /// Removes the tray icon. Call before the app exits.
  Future<void> dispose() async {
    _icon?.dispose();
    _icon = null;
    _menu?.dispose();
    _menu = null;
  }
}
