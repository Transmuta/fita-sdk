// The project's key and the ingest host (https://fita.sh/docs/sdk, "Configuration").
//
// The key tells the region and the kind: `fita_<region>_sec_…` (the secret one, server only) and
// `fita_<region>_pub_…` (the public one, for browsers and mobile). Only the public one goes in the app: the
// secret one, which would be in plain sight of anyone who opens the app, is rejected in `init`. The public API's
// (`fita_<region>_api_…`) does not send data.
//
// The address is the region's (`https://in-br.fita.sh`) or the `host` from the configuration, only over HTTPS.
// HTTP is accepted only for the machine itself (`localhost`, `127.0.0.1`, `[::1]`): the key goes in every
// request, and cannot cross the network unencrypted.

/// The key that was read. With [error], the other fields are null.
class Key {
  const Key._(this.value, this.region, this.kind, this.error);

  /// The whole key.
  final String? value;

  /// `br`, `us` or `de`.
  final String? region;

  /// `secret` or `public`.
  final String? kind;

  /// Why the key cannot be used.
  final String? error;

  /// Whether the key can be used.
  bool get ok => error == null;

  @override
  String toString() => ok ? 'Key($region, $kind)' : 'Key($error)';
}

final _key = RegExp(r'^fita_([a-z]{2})_(sec|pub)_[A-Za-z0-9_-]{8,200}$');
final _apiKey = RegExp(r'^fita_[a-z]{2}_api_');
final _hostname = RegExp(r'^[a-z0-9.-]+$');

/// Reads the project's key.
Key parseKey(String? raw) {
  final value = raw?.trim() ?? '';
  if (value.isEmpty) return const Key._(null, null, null, 'no key');
  if (_apiKey.hasMatch(value)) {
    return const Key._(null, null, null, 'the public API key does not send data: use the project\'s ingest key');
  }
  final m = _key.firstMatch(value);
  if (m == null) {
    return const Key._(null, null, null, 'the key is not in Fita\'s format (fita_br_sec_… or fita_br_pub_…)');
  }
  return Key._(value, m.group(1), m.group(2) == 'sec' ? 'secret' : 'public', null);
}

/// The ingest host, without a trailing slash, or `null` if it is not safe.
String? safeHost(String? raw) {
  final text = raw?.trim() ?? '';
  if (text.isEmpty) return null;
  for (final c in text.runes) {
    if (c <= 0x20 || c == 0x7f || c == 0x85 || c == 0xa0 || c == 0x1680 || (c >= 0x2000 && c <= 0x200a)) {
      return null;
    }
    if (c == 0x2028 || c == 0x2029 || c == 0x202f || c == 0x205f || c == 0x3000 || c == 0xfeff) return null;
  }
  // "?", "#" and "@" are not accepted even alone: the query, the fragment and the user do not go in the address
  if (text.contains('?') || text.contains('#') || text.contains('@')) return null;
  final Uri url;
  try {
    url = Uri.parse(text);
  } on FormatException {
    return null;
  }
  final scheme = url.scheme.toLowerCase();
  if (!url.hasAuthority || url.userInfo.isNotEmpty) return null;
  final host = url.host.toLowerCase();
  if (host.isEmpty) return null;
  // Dart's Uri removes the brackets from IPv6
  final local = host == 'localhost' || host == '127.0.0.1' || host == '::1';
  if (!(scheme == 'https' || (scheme == 'http' && local))) return null;
  String netloc;
  if (host.contains(':')) {
    if (host != '::1') return null;
    netloc = '[::1]';
  } else {
    // only an ASCII name: a domain with accents has to come already in punycode (xn--…)
    if (!_hostname.hasMatch(host)) return null;
    netloc = host;
  }
  final defaultPort = scheme == 'https' ? 443 : 80;
  if (url.hasPort && url.port != defaultPort) netloc = '$netloc:${url.port}';
  var out = '$scheme://$netloc${url.path}';
  while (out.endsWith('/')) {
    out = out.substring(0, out.length - 1);
  }
  return out;
}

/// The address of the key's region.
String regionHost(String region) => 'https://in-$region.fita.sh';
