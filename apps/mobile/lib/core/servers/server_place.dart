import '../../l10n/app_localizations.dart';
import '../free/free_mode.dart';
import 'server_repository.dart';

part 'server_place_names.dart';

/// Where a server is: the country its administrator set (the API's
/// `country`, and a relay's `via_country`), else read from its name.
///
/// Servers from before the field are named in the panel ("germany",
/// "Tehran", "Netherlands via Tehran"). This turns that into one place per
/// country, so "iran" and "Tehran" are the same place and read the same way
/// everywhere, in the reader's own language with a flag. A name it does not
/// know is shown as written, first letter raised, unless the server has a
/// country set.
class ServerPlace {
  const ServerPlace({required this.name, this.country, this.via});

  /// ISO 3166 code of the country traffic leaves from; null when unknown.
  final String? country;

  /// ISO code of the relay's country, for a server reached through another
  /// ("Germany via Tehran"); null for a direct one.
  final String? via;

  /// The name as written, for a place this does not know.
  final String name;
}

/// The countries the server was sent with, else "Exit via Hop" split and
/// each half read.
ServerPlace placeOf(AvailableServer server) {
  final List<String> halves = server.displayName.split(_via);
  final String? exit = server.country ?? countryIn(halves.first);
  final String? hop =
      server.viaCountry ?? (halves.length > 1 ? countryIn(halves[1]) : null);
  return ServerPlace(
    name: _raised(server.displayName.trim()),
    country: exit,
    via: hop,
  );
}

final RegExp _via = RegExp(
  r'\s+(?:via|through|از طریق)\s+',
  caseSensitive: false,
);

/// The country a name names, by country name in any of the app's languages,
/// a city, or a two-letter code standing alone. Null when none.
String? countryIn(String text) {
  final String name = text.trim().toLowerCase();
  if (name.isEmpty) {
    return null;
  }
  if (name.length == 2 && _countryNames.containsKey(name.toUpperCase())) {
    return name.toUpperCase();
  }
  final String? exact = _byName[name] ?? _placeAliases[name];
  if (exact != null) {
    return exact;
  }
  // "germany-2", "Frankfurt 1", "netherlands (backup)": a known name as
  // one of its words. The longest first, so "south korea" beats "korea".
  final String spaced =
      ' ${name.replaceAll(RegExp(r'[^\p{L}\p{M}]+', unicode: true), ' ')} ';
  for (final String key in _keysLongestFirst) {
    if (spaced.contains(' $key ')) {
      return _byName[key] ?? _placeAliases[key];
    }
  }
  return null;
}

final Map<String, String> _byName = <String, String>{
  for (final MapEntry<String, List<String>> entry in _countryNames.entries)
    for (final String name in entry.value) name.toLowerCase(): entry.key,
};

final List<String> _keysLongestFirst = <String>[
  ..._byName.keys,
  ..._placeAliases.keys,
]..sort((String a, String b) => b.length.compareTo(a.length));

/// [iso]'s name in [language], English where the app has no name for it.
String? countryName(String iso, String language) {
  final List<String>? names = _countryNames[iso];
  if (names == null) {
    return null;
  }
  final int at = _nameLanguages.indexOf(language);
  return names[at < 0 ? 0 : at];
}

String _raised(String name) =>
    name.isEmpty ? name : name[0].toUpperCase() + name.substring(1);

/// How a server is called on screen: "Germany", "Germany, via Iran", or its
/// own name for a place this does not know and for a group of this
/// device's own links. Two servers in one place are told apart by number.
class ServerLabel {
  const ServerLabel({required this.title, required this.place});

  final String title;
  final ServerPlace place;
}

Map<String, ServerLabel> serverLabels(
  List<AvailableServer> servers,
  AppText text,
  String language,
) {
  final Map<String, ServerLabel> labels = <String, ServerLabel>{};
  final Map<String, int> seen = <String, int>{};
  for (final AvailableServer server in servers) {
    final ServerPlace place = isOwnLinkCode(server.code)
        ? ServerPlace(name: _raised(server.displayName.trim()))
        : placeOf(server);
    final String? exit = place.country == null
        ? null
        : countryName(place.country!, language);
    final String? hop = place.via == null
        ? null
        : countryName(place.via!, language);
    String title = exit == null
        ? place.name
        : hop == null
        ? exit
        : text.serverVia(exit, hop);
    final int count = (seen[title] ?? 0) + 1;
    seen[title] = count;
    if (count > 1) {
      title = '$title $count';
    }
    labels[server.code] = ServerLabel(title: title, place: place);
  }
  return labels;
}
