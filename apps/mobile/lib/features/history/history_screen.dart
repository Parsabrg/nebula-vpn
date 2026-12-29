import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/format/bytes.dart';
import '../../core/format/dates.dart';
import '../../core/history/connection_history.dart';
import '../../core/servers/server_place.dart';
import '../../core/servers/server_repository.dart';
import '../../core/tunnel/tunnel_traffic.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/nebula/nebula_data.dart';
import '../../core/widgets/nebula/nebula_feedback.dart';
import '../../core/widgets/nebula/nebula_page.dart';
import '../../core/widgets/nebula/nebula_rows.dart';
import '../../core/widgets/refresh_while_visible.dart';
import '../../l10n/app_localizations.dart';
import '../devices/devices_controller.dart';
import '../devices/devices_state.dart';
import 'history_controller.dart';

/// Past connections and the data of each day, kept on this device only and
/// only while the person has it on.
class HistoryScreen extends ConsumerStatefulWidget {
  const HistoryScreen({super.key});

  @override
  ConsumerState<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends ConsumerState<HistoryScreen>
    with RefreshWhileVisible<HistoryScreen> {
  @override
  Duration get refreshInterval => const Duration(seconds: 5);

  /// The running connection's figures, while somebody looks at them.
  @override
  void refresh() => unawaited(ref.read(historyProvider.notifier).sample());

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    final ConnectionHistory? history = ref.watch(historyProvider);
    final HistoryController controller = ref.read(historyProvider.notifier);
    final bool connected = ref.watch(
      devicesControllerProvider.select((DevicesState s) => s.tunnelEstablished),
    );
    final DateTime now = DateTime.now();
    // By the names the other screens use.
    final List<AvailableServer> servers = ref.watch(
      devicesControllerProvider.select((DevicesState s) => s.servers),
    );
    final Map<String, ServerLabel> labels = serverLabels(
      servers,
      text,
      Localizations.localeOf(context).languageCode,
    );
    final Map<String, String> names = <String, String>{
      for (final AvailableServer s in servers)
        s.displayName: ?labels[s.code]?.title,
    };

    Future<bool> sure() async =>
        history!.sessions.isEmpty ||
        await showNebulaConfirm(
          context,
          title: text.historyDeleteTitle,
          action: text.clear,
          cancel: text.cancel,
          destructive: true,
        );

    return NebulaPage(
      title: text.history,
      children: <Widget>[
        const SizedBox(height: 16),
        NebulaRowGroup(
          children: <Widget>[
            NebulaSwitchRow(
              icon: Icons.history,
              title: text.historyKeep,
              subtitle: text.historyKeepMeta,
              value: history != null,
              onChanged: (bool on) async {
                if (on || await sure()) {
                  await controller.setOn(on: on);
                }
              },
            ),
          ],
        ),
        if (history != null && history.sessions.isEmpty)
          NebulaEmptyState(icon: Icons.history, title: text.historyEmpty),
        if (history != null && history.sessions.isNotEmpty) ...<Widget>[
          NebulaSectionLabel(text.historyDataUsed),
          NebulaRowGroup(
            children: <Widget>[
              for (int back = 0; back < 7; back++)
                if (back == 0 || _on(history, now, back) > 0)
                  NebulaRow(
                    title: back == 0
                        ? text.historyToday
                        : formatShortDate(context, _day(now, back)),
                    trailing: NebulaRowTrailing.value(
                      context,
                      formatBytes(_on(history, now, back)),
                    ),
                  ),
              NebulaRow(
                title: text.historyLast30Days,
                trailing: NebulaRowTrailing.value(
                  context,
                  formatBytes(
                    <int>[
                      for (int back = 0; back < 30; back++)
                        _on(history, now, back),
                    ].reduce((int a, int b) => a + b),
                  ),
                ),
              ),
            ],
          ),
          NebulaSectionLabel(text.historyConnections),
          NebulaRowGroup(
            children: <Widget>[
              for (final (int i, HistorySession s) in history.sessions.indexed)
                NebulaRow(
                  title: s.protocol.isEmpty
                      ? names[s.server] ?? s.server
                      : '${names[s.server] ?? s.server} · ${s.protocol}',
                  subtitle: <String>[
                    '${formatShortDate(context, s.start)}, '
                        '${TimeOfDay.fromDateTime(s.start).format(context)}'
                        ' · ${formatTunnelDuration(s.seen.difference(s.start))}',
                    switch (s.end) {
                      HistoryEnd.you => text.historyEndYou,
                      HistoryEnd.changed => text.historyEndChanged,
                      HistoryEnd.lost => text.historyEndLost,
                      HistoryEnd.outside => text.historyEndOutside,
                      null =>
                        i == 0 && connected
                            ? text.historyNow
                            : text.historyEndUnknown,
                    },
                    if (s.stalls > 0) text.historyStalls(s.stalls),
                  ].join('\n'),
                  trailing: NebulaRowTrailing.value(
                    context,
                    formatBytes(s.rxBytes + s.txBytes),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 16),
          NebulaButton.text(
            label: text.clear,
            onPressed: () async {
              if (await sure()) {
                unawaited(controller.clear());
              }
            },
          ),
        ],
      ],
    );
  }

  /// By the calendar: a day is not always 24 hours.
  static DateTime _day(DateTime now, int back) =>
      DateTime(now.year, now.month, now.day - back);

  static int _on(ConnectionHistory history, DateTime now, int back) {
    final ({int rx, int tx})? d =
        history.days[ConnectionHistory.dayOf(_day(now, back))];
    return d == null ? 0 : d.rx + d.tx;
  }
}
