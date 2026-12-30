/// The consent for Analytics.
enum FitaConsent {
  /// Analytics goes out (the default).
  granted,

  /// Analytics waits for `Fita.consent(true)`, and nothing that identifies the device is written to it.
  pending,
}

/// What else to hide, and what to release.
///
/// Passwords, tokens, keys, `authorization` and cookies are hidden, and so are CPF, CNPJ and cards; `true`, `false`
/// and a count of tokens stay. [allow] releases an exact field name, and `patterns: false` turns off the search for
/// documents by format in the text. `Bearer …` and a JWT never leave the app.
class FitaRedact {
  /// The default, with what else to hide and what to release.
  const FitaRedact({this.fields = const [], this.expressions = const [], this.allow = const [], this.patterns = true});

  /// Hides the fields whose name contains one of these (ignoring case, hyphens and underscores), whatever the value.
  final List<String> fields;

  /// Hides the fields whose name matches one of these expressions.
  final List<RegExp> expressions;

  /// Releases an exact name, a credential's included: the value goes to Fita in the clear, and the SDK warns.
  final List<String> allow;

  /// `false` turns off the search for CPF, CNPJ and cards in the text.
  final bool patterns;
}

/// How logs and events are gathered before they go: whichever comes first sends them. The defaults of [maxItems] and
/// [maxBytes] are also their maximum.
class FitaBatch {
  /// The default is every second, or 100 items, or 60 KB.
  const FitaBatch({this.interval = const Duration(seconds: 1), this.maxItems = 100, this.maxBytes = 60 * 1024});

  /// How often to send: from 0.1 s to 60 s.
  final Duration interval;

  /// The most items in a request.
  final int maxItems;

  /// The most bytes in a request.
  final int maxBytes;
}

/// The cap on a loop that logs without stopping: what goes over is dropped, and one log says how many were. Warnings
/// and errors count apart.
class FitaBurst {
  /// The default is 10,000 logs per 5 s.
  const FitaBurst({this.max = 10000, this.period = const Duration(seconds: 5)});

  /// No cap.
  static const off = FitaBurst(max: 0);

  /// The most logs in a [period].
  final int max;

  /// How long the count lasts.
  final Duration period;
}

/// An item to send, as `beforeSend` receives it: the kind (`log`, `error`, `event` or `span`) and the data in JSON.
class FitaItem {
  /// An item to send.
  FitaItem(this.kind, this.data);

  /// `log`, `error`, `event` or `span`.
  final String kind;

  /// The data, which `beforeSend` can change.
  Map<String, Object?> data;
}

/// How the SDK works. Everything has a default; the most common is to change [env] and [release].
///
/// The `--dart-define` constants (`FITA_KEY`, `FITA_HOST`, `FITA_ENV`, `FITA_RELEASE`, `FITA_SERVICE`,
/// `FITA_LOG_LEVEL`, `FITA_ENABLED`) win over the code.
class FitaOptions {
  /// The options.
  const FitaOptions({
    this.host,
    this.env,
    this.release,
    this.service,
    this.logLevel,
    this.consent = FitaConsent.granted,
    this.redact = const FitaRedact(),
    this.beforeSend,
    this.keepProperties = const [],
    this.ignoreErrors = const [],
    this.burst = const FitaBurst(),
    this.batch = const FitaBatch(),
    this.tracePropagationTargets = const [],
    this.traces = true,
    this.captureErrors = true,
    this.capturePrint = true,
    this.nativeCrashes = true,
    this.appHangs = true,
    this.bufferBytes = 5 * 1024 * 1024,
    this.enabled = true,
  });

  /// Another ingest host (a proxy of the app's own). HTTPS only; HTTP only for the machine itself.
  final String? host;

  /// The environment: `production` by default. In `development`, the SDK writes to the console what it would send,
  /// and does not send it.
  final String? env;

  /// The app's version. By default, the version and the build number (`2.14.1+42`).
  final String? release;

  /// The app's name in the logs and in the errors. By default, the app's id (`com.shop.app`).
  final String? service;

  /// The minimum level of the logs sent: `info` in production, `debug` elsewhere.
  final String? logLevel;

  /// [FitaConsent.pending] holds Analytics until `Fita.consent(true)`.
  final FitaConsent consent;

  /// What else to hide, and what to release.
  final FitaRedact redact;

  /// Receives each item and returns it changed, or `null` not to send it. Redaction runs afterwards.
  final FitaItem? Function(FitaItem item)? beforeSend;

  /// The user's properties (`Fita.identify(id, properties: …)`) that Fita keeps, shown on the person's page and
  /// usable in cohorts. The others only decide flags. None by default.
  final List<String> keepProperties;

  /// Errors that never go to Fita, by a text or a [RegExp] found in the message or in `Type: message`. In an
  /// obfuscated app the type's name changes: there, use the message.
  final List<Pattern> ignoreErrors;

  /// The cap on a loop that logs without stopping. [FitaBurst.off] turns it off.
  final FitaBurst burst;

  /// How logs and events are gathered before they go. Errors go right away.
  final FitaBatch batch;

  /// Where the `traceparent` goes: the host of the app's API (`api.shop.example`, which also applies to the
  /// subdomains), the start of the address (`https://api.shop.example/v1`) or a [RegExp]. Empty by default.
  final List<Pattern> tracePropagationTargets;

  /// `false` never sends the device's traces: how the app started, the screens until their first drawing, and the
  /// requests of `Fita.request`. With `true`, how many go is chosen in the project's settings, in Fita: none, until
  /// someone turns them on. They count as traces in the plan.
  final bool traces;

  /// The error nobody handled (`FlutterError.onError` and `PlatformDispatcher.onError`).
  final bool captureErrors;

  /// `print` and `debugPrint` become logs (only with `appRunner`, which runs the app in the SDK's zone). A line
  /// printed as JSON becomes a log with its own level and fields.
  final bool capturePrint;

  /// Crashes in the native part of the app (Java on Android, signals and exceptions on iOS), through the Android
  /// and iOS SDKs that come inside this one.
  final bool nativeCrashes;

  /// The main thread being stuck (the ANR on Android, the app hang on iOS).
  final bool appHangs;

  /// The cap on what waits on the device without internet, in bytes: 5 MB.
  final int bufferBytes;

  /// `false` turns everything off without removing the calls from the code.
  final bool enabled;
}
