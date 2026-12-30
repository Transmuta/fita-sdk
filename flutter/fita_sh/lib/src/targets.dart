// Which addresses get the `traceparent`: none by default, and otherwise only the app's own API. The trace's id does
// not leak to another company's service.

import 'safe.dart';

/// Whether [url] is one of the [targets]: a host, which includes its subdomains (`api.shop.example`, or with its
/// port), the start of an address, up to the end of a piece of it (`https://api.shop.example/v1`), a regular
/// expression over the whole address, or `*`.
bool isTarget(Uri url, List<Pattern> targets) {
  if (targets.isEmpty || !url.hasAuthority) return false;
  final text = url.toString();
  return targets.any((target) => attempt(() => _matches(target, url, text), false));
}

bool _matches(Pattern target, Uri url, String text) {
  if (target is! String) return target.allMatches(text).isNotEmpty;
  final name = target.trim().toLowerCase();
  if (name.isEmpty) return false;
  if (name == '*') return true;
  if (name.contains('://')) {
    if (!text.toLowerCase().startsWith(name)) return false;
    // `https://api.shop.example` is not the start of `https://api.shop.example.other.site`
    return text.length == name.length || name.endsWith('/') || '/?#'.contains(text[name.length]);
  }
  final host = url.host.toLowerCase();
  if (name.startsWith('*.')) return host.endsWith(name.substring(1));
  return host == name || host.endsWith('.$name') || name == '$host:${url.port}';
}
