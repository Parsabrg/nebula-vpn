/// The new layout under trial: a round power control on Connect, tap a
/// location to connect, and the sheen-and-edge glass. On only in the
/// preview build (`--dart-define=NEBULA_NEW_LAYOUT=true`), which installs
/// beside the everyday app, so both can be used side by side.
const bool kNewLayout = bool.fromEnvironment('NEBULA_NEW_LAYOUT');
