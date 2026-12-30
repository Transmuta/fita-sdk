// Which names hide their value: the first half of what does not leave the app (`redact.dart` is the other, the text
// and the walk through a value). The rule is version 2 of `contract/redact.json`.

import 'safe.dart';

/// A field's name without case, hyphens or underscores.
String normalize(String name) => name.toLowerCase().replaceAll(_notName, '');

final _notName = RegExp('[^a-z0-9]');

// The names of credentials, which count anywhere in the field's name (`accesstoken`).
const _credentials = [
  'senha', 'password', 'passwd', 'secret', 'token', 'apikey', 'privatekey', 'credential', //
  'authorization', 'cookie', 'csrf', 'xsrf',
];

// The names of personal data, which count as a whole word of the name: `card_number` and `cardNumber`, and not
// `discard`. The last three are the ones people write together.
final _personal = RegExp(r'^(?:cart(?:ao|oes)|cards?|cvvs?|cpfs?|cnpjs?|creditcards?|debitcards?|cardnumbers?)$');

// The words of a parameter with a secret's name, in an address or in a line of text (`?code=…`).
final _secretWord = RegExp('token|key|senha|secret|password|passwd|code|signature|sig|auth', caseSensitive: false);

final _camel = RegExp('([a-z])([A-Z])');
final _acronym = RegExp('([A-Z])([A-Z][a-z])');
final _betweenWords = RegExp('[^a-z]+');

bool _isCredential(String normalized) => _credentials.any(normalized.contains);

String _split(Match m) => '${m[1]} ${m[2]}';

// `cardNumber`, `CPFCliente` and `user.card_2` have `card`, `cpf` and `card`
List<String> _words(String name) =>
    name.replaceAllMapped(_camel, _split).replaceAllMapped(_acronym, _split).toLowerCase().split(_betweenWords);

// What a name does to its value. `true` and `false` cannot be a secret, and neither can a count: a number under
// `tokens`, in the plural, with nothing else of a credential in the name. Any other number may be one
// (`reset_token: 482913`).
enum _Rule { open, hidden, unlessBool, unlessCount }

/// The redaction policy: which names are secret, and whether to look for documents in the text.
class Policy {
  /// Builds the policy with the extra fields, the expressions, `allow` and the document search.
  Policy({
    List<String> fields = const [],
    List<RegExp> expressions = const [],
    List<String> allow = const [],
    this.patterns = true,
  }) : _added = [
         for (final f in fields)
           if (normalize(f).isNotEmpty) normalize(f),
       ],
       _expressions = List.of(expressions),
       _allowed = {
         for (final a in allow)
           if (normalize(a).isNotEmpty) normalize(a),
       },
       released = List.unmodifiable([
         for (final a in allow)
           if (_isCredential(normalize(a))) a,
       ]);

  /// Whether to look for cards, CPF and CNPJ in the text.
  final bool patterns;

  /// The names in `allow` that are a credential's: the app chose to send them, and the SDK warns.
  final List<String> released;

  final List<String> _added;
  final List<RegExp> _expressions;
  final Set<String> _allowed;

  // The same names come in every log: each one is judged once.
  final Map<String, _Rule> _fields = {};
  final Map<String, _Rule> _params = {};

  /// Whether this field's [value] goes out as `[redacted]`. Without the value, the name alone decides.
  bool isSecretName(String name, [Object? value]) => _hides(_known(_fields, name, _judgeField), value);

  /// The same for a parameter in a text (`?code=…`), whose list of names is longer.
  bool isSecretParam(String name, Object? value) =>
      _hides(_known(_params, name, _judgeParam), value) && !_isTimeToDecode(name, value);

  /// How long Ecto took to read the rows, `decode=1.5ms`, whose name has `code` in it.
  bool _isTimeToDecode(String name, Object? value) {
    if (value is! String || !_time.hasMatch(value)) return false;
    final n = normalize(name);
    return n == 'decode' && _chosen(name, n) == null;
  }

  static final _time = RegExp(r'^\d+(?:\.\d+)?(?:ms|[uµμn]?s)$');

  static bool _hides(_Rule rule, Object? value) => switch (rule) {
    _Rule.open => false,
    _Rule.hidden => true,
    _Rule.unlessBool => value is! bool,
    _Rule.unlessCount => value is! bool && value is! num && value is! BigInt,
  };

  static _Rule _known(Map<String, _Rule> known, String name, _Rule Function(String name) judge) {
    final before = known[name];
    if (before != null) return before;
    final rule = judge(name);
    // the names come from the app: neither endless ones nor an endless number of them stay in memory
    if (name.length > 100) return rule;
    if (known.length >= 1000) known.clear();
    return known[name] = rule;
  }

  _Rule _judgeField(String name) {
    final n = normalize(name);
    return _chosen(name, n) ??
        (_isCredential(n) || _words(name).any(_personal.hasMatch) ? _harmless(name, _isCredential) : _Rule.open);
  }

  _Rule _judgeParam(String name) =>
      _secretWord.hasMatch(name) ? _chosen(name, normalize(name)) ?? _harmless(name, _secretWord.hasMatch) : _Rule.open;

  // what the app chose comes first: the name it lets through, and the one it hides whatever the value
  _Rule? _chosen(String name, String normalized) {
    if (_allowed.contains(normalized)) return _Rule.open;
    if (_added.any(normalized.contains)) return _Rule.hidden;
    for (final e in _expressions) {
      // an expression of the app's that breaks hides nothing, and does not lose the item
      if (attempt(() => e.hasMatch(name), false)) return _Rule.hidden;
    }
    return null;
  }

  static _Rule _harmless(String name, bool Function(String rest) isSecret) {
    final words = _words(name);
    final rest = [
      for (final w in words)
        if (w != 'tokens') w,
    ];
    return rest.length < words.length && !isSecret(rest.join()) ? _Rule.unlessCount : _Rule.unlessBool;
  }
}
