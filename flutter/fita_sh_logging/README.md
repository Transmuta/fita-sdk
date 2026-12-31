# fita_sh_logging

The [`logging`](https://pub.dev/packages/logging) package going to [Fita](https://fita.sh), through `fita_sh`. `logging` belongs to the app, within a version range (`>=1.2.0 <2.0.0`): this package does not bring in another copy.

```sh
flutter pub add 'fita_sh:>=0.2.0 <0.3.0' 'fita_sh_logging:>=0.2.0 <0.3.0'
```

```dart
Future<void> main() async {
    await Fita.init(key: 'fita_br_pub_…', appRunner: () => runApp(const ShopApp()));
  Logger.root.level = Level.INFO;
  FitaLogging.attach();
}

Logger('shop').info('order 88231 confirmed');
```

Each record becomes a Fita log at the equivalent level (`FINE` and below are `debug`, `INFO` is `info`, `WARNING` is `warn`, `SEVERE` and `SHOUT` are `error`), with the logger's name in `logger` and the error in `error`, with its stack. The redaction in `fita_sh` runs on every log: passwords, tokens and cookies become `[redacted]`.
