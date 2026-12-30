// What a span says of an address and of a screen, without what can be a secret or a person (`urls` and `screens`, in
// `contract/device_spans.json`): no query, no fragment, no user and password, and no piece that came filled in.

import 'text.dart';

const _maxAddress = 1000;
const _maxScreen = 300;
const _hidden = '[redacted]';

// http(s)://[user[:password]@]host[:port][/path], up to the query or the fragment
final _httpUrl = RegExp(
  r'^(https?)://(?:[^/?#\\]*@)?(\[[0-9a-f:.]+\]|[^\s/?#@:\\[\]]+)(?::(\d{0,5}))?(/[^?#]*)?(?:[?#]|$)',
  caseSensitive: false,
);
const _defaultPorts = {'http': '80', 'https': '443'};

/// The hosts that carry the secret in the path (`secret_hosts`, in `contract/breadcrumbs.json`).
const _secretHosts = {
  'hooks.slack.com',
  'discord.com',
  'discordapp.com',
  'api.telegram.org',
  'webhook.office.com',
  'outlook.office.com',
};

final _digit = RegExp('[0-9]');
final _letter = RegExp('[A-Za-z]');

/// A long piece with letters and digits mixed: a token, a key or an id.
bool _isMixed(String text) => text.length >= 16 && text.contains(_digit) && text.contains(_letter);

bool _isSecret(String piece) =>
    piece.length >= 32 || piece.contains('@') || piece.contains(':') || piece.contains('%40') || _isMixed(piece);

String _cleanPath(String host, String path) {
  if (_secretHosts.contains(host) || host.endsWith('.webhook.office.com')) return path == '/' ? path : '/$_hidden';
  return [for (final piece in path.split('/')) _isSecret(piece) ? _hidden : piece].join('/');
}

/// The address of a request, whole and only its path, or `null` for what is not HTTP or cannot be read.
({String url, String path})? cleanAddress(String raw) {
  final m = _httpUrl.firstMatch(raw.trim());
  if (m == null) return null;
  final scheme = m[1]!.toLowerCase();
  final host = m[2]!.toLowerCase();
  final given = m[3] ?? '';
  final port = given.isEmpty || given == _defaultPorts[scheme] ? '' : ':$given';
  final path = _cleanPath(host, (m[4] ?? '/').replaceAll(r'\', '/').replaceAll(RegExp(r'\s'), '%20'));
  return (url: cut('$scheme://$host$port$path', _maxAddress), path: cut(path, _maxAddress));
}

final _uuid = RegExp(r'^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$', caseSensitive: false);
final _number = RegExp(r'^[0-9][0-9 .\-_+()]*$');
// a template's parameter (`:id`) starts with the colon
final _personal = RegExp('@|%40|%3a|.:', caseSensitive: false);

bool _isFilled(String piece) =>
    _number.hasMatch(piece) ||
    piece.contains(_personal) ||
    _uuid.hasMatch(piece) ||
    piece.split(RegExp('[-_.]')).any(_isMixed);

/// The template of a screen's name: `/order/:id`, also when the app gave `/order/8123`. Empty without a name.
String screenTemplate(String? name) {
  final path = (name ?? '').split(RegExp('[?#]')).first.trim();
  if (path.isEmpty) return '';
  final pieces = '/${path.replaceFirst(RegExp('^/+'), '')}'.split('/');
  return cut([for (final piece in pieces) _isFilled(piece) ? ':id' : piece].join('/'), _maxScreen);
}
