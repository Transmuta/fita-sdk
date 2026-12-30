// The time of a screen, with a real `Navigator` and real frames; only what Flutter's engine reports of each one
// (`FrameTiming`) comes from the test.

import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:fita_sh/fita_sh.dart';
import 'package:fita_sh/src/client.dart';
import 'package:fita_sh/src/drawing.dart';
import 'package:flutter/foundation.dart';
// what comes after it is a package of its own, which the SDK does not depend on
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

const key = 'fita_br_pub_test1234567890';

/// Flutter's, with the two things that the tests' one leaves out: when the first frame is on the screen, and who listens
/// to the frames (in debug, Flutter itself always does, since before this one is ready).
class Binding extends AutomatedTestWidgetsFlutterBinding {
  final listeners = <TimingsCallback>[];

  @override
  bool firstFrameRasterized = false;

  @override
  void addTimingsCallback(TimingsCallback callback) {
    if (isReady) listeners.add(callback);
    super.addTimingsCallback(callback);
  }

  @override
  void removeTimingsCallback(TimingsCallback callback) {
    listeners.remove(callback);
    super.removeTimingsCallback(callback);
  }

  bool isReady = false;
}

late final Binding binding;

/// The engine: it says when each frame was over, up to a second later, several at a time.
class Engine {
  Engine(this.tester) {
    final before = Drawing.frameNumber;
    Drawing.frameNumber = () => _frame;
    binding.firstFrameRasterized = false;
    addTearDown(() => Drawing.frameNumber = before);
  }

  final WidgetTester tester;
  int _frame = 0;
  final _waiting = <FrameTiming>[];

  /// A frame, whose raster took [raster] ms.
  Future<void> frame({Duration after = Duration.zero, int raster = 10, bool isDropped = false}) async {
    _frame++;
    await tester.pump(after);
    if (isDropped) return;
    const build = 5000000; // another clock: only the differences count
    _waiting.add(
      FrameTiming(
        vsyncStart: build - 9000,
        buildStart: build - 8000,
        buildFinish: build,
        rasterStart: build + 1000,
        rasterFinish: build + raster * 1000,
        rasterFinishWallTime: DateTime.now().microsecondsSinceEpoch - 3000,
        frameNumber: _frame,
      ),
    );
  }

  /// What happened reaches the app.
  void report() {
    binding.firstFrameRasterized = true;
    tester.platformDispatcher.onReportTimings?.call(List.of(_waiting));
    _waiting.clear();
  }

  bool get isListenedTo => binding.listeners.isNotEmpty;
}

/// A router with the order of things of go_router 18: the provider tells at the call, the parser redirects (at once or
/// later), and the delegate tells right before the build. A location is the list of the pages; `shell:/x` is a page
/// without a name with a navigator inside, `tabs:1:/x` keeps one navigator per tab, and `ahead:/x:/y` builds a second one
/// that is not on the screen.
class Go implements RouterConfig<List<String>> {
  final provider = _Provider();
  final delegate = _Delegate();
  Future<List<String>> Function(List<String> pages)? redirect;

  void go(List<String> pages) => provider.go(pages);

  @override
  RouteInformationProvider get routeInformationProvider => provider;
  @override
  RouterDelegate<List<String>> get routerDelegate => delegate;
  @override
  late final RouteInformationParser<List<String>> routeInformationParser = _Parser(this);
  @override
  final BackButtonDispatcher backButtonDispatcher = RootBackButtonDispatcher();
}

class _Provider extends RouteInformationProvider with ChangeNotifier {
  int listeners = 0;

  @override
  RouteInformation value = RouteInformation(uri: Uri.parse('/'), state: const ['/home']);

  void go(List<String> pages) {
    value = RouteInformation(uri: Uri.parse('/'), state: pages);
    notifyListeners();
  }

  @override
  void addListener(VoidCallback listener) {
    listeners++;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    listeners--;
    super.removeListener(listener);
  }
}

class _Parser extends RouteInformationParser<List<String>> {
  _Parser(this._go);

  final Go _go;

  @override
  Future<List<String>> parseRouteInformation(RouteInformation routeInformation) {
    final pages = routeInformation.state! as List<String>;
    return _go.redirect?.call(pages) ?? SynchronousFuture(pages);
  }
}

class _Delegate extends RouterDelegate<List<String>>
    with ChangeNotifier, PopNavigatorRouterDelegateMixin<List<String>> {
  List<String> _pages = const [];

  @override
  final navigatorKey = GlobalKey<NavigatorState>();

  void show(List<String> pages) {
    _pages = pages;
    notifyListeners();
  }

  @override
  Future<void> setNewRoutePath(List<String> configuration) {
    if (!listEquals(_pages, configuration)) show(configuration);
    return SynchronousFuture(null);
  }

  @override
  Widget build(BuildContext context) =>
      _navigator(navigatorKey, Fita.observer, _pages, onRemoved: (page) => _pages = [..._pages]..remove(page.name));

  static Widget _navigator(
    Key? key,
    NavigatorObserver observer,
    List<String> pages, {
    void Function(Page<Object?> page)? onRemoved,
  }) => Navigator(
    key: key,
    observers: [observer],
    pages: [for (final page in pages) _page(page)],
    onDidRemovePage: onRemoved ?? (_) {},
  );

  static Page<void> _page(String name) => switch (name.split(':')) {
    ['shell', final inside] => MaterialPage(
      key: const ValueKey('shell'),
      child: _navigator(null, FitaNavigatorObserver(), [inside]),
    ),
    ['tabs', final index, final inside] => MaterialPage(
      key: const ValueKey('tabs'),
      child: _Tabs(int.parse(index), inside),
    ),
    ['ahead', final first, final second] => MaterialPage(
      key: const ValueKey('ahead'),
      child: IndexedStack(
        children: [
          _navigator(null, FitaNavigatorObserver(), [first]),
          TickerMode(enabled: false, child: _navigator(null, FitaNavigatorObserver(), [second])),
        ],
      ),
    ),
    _ => MaterialPage(key: ValueKey(name), name: name, child: Text(name)),
  };
}

class _Tabs extends StatefulWidget {
  const _Tabs(this.index, this.page);

  final int index;
  final String page;

  @override
  State<_Tabs> createState() => _TabsState();
}

class _TabsState extends State<_Tabs> {
  final _inside = <int, Widget>{};

  @override
  Widget build(BuildContext context) {
    _inside[widget.index] ??= _Delegate._navigator(null, FitaNavigatorObserver(), [widget.page]);
    return IndexedStack(
      index: widget.index,
      children: [
        for (var i = 0; i < 2; i++) TickerMode(enabled: i == widget.index, child: _inside[i] ?? const SizedBox()),
      ],
    );
  }
}

void main() {
  binding = Binding()..isReady = true;
  late Directory tmp;
  late FakeTransport net;
  late FakeDevice device;
  late Duration clock;
  final navigator = GlobalKey<NavigatorState>();

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('fita-drawing-');
    net = FakeTransport()..settingsBody = '{"traces":{"sample_rate":1}}';
    // without a folder: the disk does not follow the test's time
    device = FakeDevice(null);
    clock = Duration.zero;
    Fita.debugClient = () => Client(device: device, transport: net, clock: () => clock);
  });
  tearDown(() async {
    Fita.debugReset();
    await deleteFolder(tmp);
  });

  Route<void> page(RouteSettings settings) =>
      MaterialPageRoute<void>(settings: settings, builder: (_) => const Text('x'));

  /// The app open on `/home`, with its first frame already on the screen.
  Future<Engine> open(WidgetTester tester, {List<NavigatorObserver>? observers, Widget? app}) async {
    final engine = Engine(tester);
    await Fita.init(
      key: key,
      options: const FitaOptions(host: 'http://127.0.0.1:9'),
    );
    await tester.pumpWidget(
      app ??
          MaterialApp(
            navigatorKey: navigator,
            navigatorObservers: observers ?? [Fita.observer],
            initialRoute: '/home',
            onGenerateInitialRoutes: (name) => [page(RouteSettings(name: name))],
            onGenerateRoute: page,
          ),
    );
    await engine.frame();
    engine.report();
    await tester.pump(const Duration(milliseconds: 1));
    expect(engine.isListenedTo, isFalse, reason: 'with nothing to wait for, Flutter reports nothing');
    return engine;
  }

  /// The screens that Fita got, with their ms.
  Future<List<Object?>> screens(WidgetTester tester) async {
    final flushed = Fita.flush();
    await tester.pump(const Duration(seconds: 1));
    await flushed;
    final out = [
      for (final span in net.spans)
        (
          attributeOf(span, 'fita.page'),
          (BigInt.parse(span['endTimeUnixNano']! as String) - BigInt.parse(span['startTimeUnixNano']! as String)) ~/
              BigInt.from(1000000),
        ),
    ].map((it) => '${it.$1} ${it.$2}').toList();
    final closed = Fita.close(Duration.zero);
    await tester.pump(const Duration(seconds: 1));
    await closed;
    await tester.pumpWidget(const SizedBox());
    return out;
  }

  /// The frames that show what the app has just done, [ms] later: Flutter keeps a new page out of sight in the first.
  Future<void> shows(Engine engine, {int ms = 100}) async {
    clock += Duration(milliseconds: ms);
    await engine.frame();
    await engine.frame();
  }

  /// The navigation, and what shows it.
  Future<void> go(Engine engine, void Function(NavigatorState navigator) how, {int ms = 100}) async {
    how(navigator.currentState!);
    await shows(engine, ms: ms);
  }

  testWidgets('from the navigation to the end of the frame with the screen; the first one belongs to the start', (
    tester,
  ) async {
    final engine = await open(tester);
    await go(engine, (it) => it.pushNamed('/checkout'));
    await engine.frame();
    await go(engine, (it) => it.pushReplacementNamed('/order/8123'), ms: 300);
    engine.report();
    await engine.frame(after: const Duration(seconds: 1));
    await go(engine, (it) => it.pop(), ms: 20);
    engine.report();
    expect(engine.isListenedTo, isFalse);
    expect(await screens(tester), ['/checkout 110', '/order/:id 310', '/home 30']);
  });

  testWidgets('two in a row, before anything is drawn, are one wait', (tester) async {
    final engine = await open(tester);
    unawaited(navigator.currentState!.pushNamed('/splash'));
    clock += const Duration(milliseconds: 40);
    await go(engine, (it) => it.pushReplacementNamed('/feed'), ms: 60);
    engine.report();
    expect(await screens(tester), ['/feed 110']);
  });

  testWidgets('a dialog is no screen, nor is what is under it when it closes', (tester) async {
    final engine = await open(tester);
    await go(engine, (it) => showDialog<void>(context: it.context, builder: (_) => const Text('sure?')));
    await go(engine, (it) => it.pop());
    engine.report();
    expect(await screens(tester), isEmpty);
  });

  testWidgets('a page without a name is not measured, nor the one it covered before it was drawn', (tester) async {
    final engine = await open(tester);
    unawaited(navigator.currentState!.pushNamed('/checkout'));
    await go(engine, (it) => it.push(page(const RouteSettings())));
    engine.report();
    expect(await screens(tester), isEmpty);
  });

  testWidgets('a frame that never reached the screen has no end', (tester) async {
    final engine = await open(tester);
    unawaited(navigator.currentState!.pushNamed('/checkout'));
    await engine.frame();
    await engine.frame(isDropped: true);
    await engine.frame();
    engine.report();
    expect(engine.isListenedTo, isFalse);
    expect(await screens(tester), isEmpty);
  });

  testWidgets('nor does one the engine does not number', (tester) async {
    final engine = await open(tester);
    unawaited(navigator.currentState!.pushNamed('/checkout'));
    Drawing.frameNumber = () => -1;
    await tester.pump();
    await tester.pump();
    expect(engine.isListenedTo, isFalse);
    expect(await screens(tester), isEmpty);
  });

  testWidgets('nor when the app left the screen in the middle, nor past 10 s', (tester) async {
    final engine = await open(tester);
    unawaited(navigator.currentState!.pushNamed('/left'));
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    for (final state in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await engine.frame();
    engine.report();
    await go(engine, (it) => it.pushNamed('/slow'), ms: 10000);
    engine.report();
    expect(await screens(tester), isEmpty);
  });

  testWidgets('a page with a Hero: the frame that only measures it does not count', (tester) async {
    Widget hero(String text) => Hero(tag: 'photo', child: Text(text));
    final engine = await open(
      tester,
      app: MaterialApp(
        navigatorKey: navigator,
        navigatorObservers: [Fita.observer],
        initialRoute: '/home',
        onGenerateInitialRoutes: (name) => [
          MaterialPageRoute<void>(
            settings: RouteSettings(name: name),
            builder: (_) => hero('a'),
          ),
        ],
        onGenerateRoute: (settings) => MaterialPageRoute<void>(settings: settings, builder: (_) => hero('b')),
      ),
    );
    unawaited(navigator.currentState!.pushNamed('/photo'));
    clock += const Duration(milliseconds: 100);
    await engine.frame();
    clock += const Duration(milliseconds: 16);
    await engine.frame(after: const Duration(milliseconds: 16));
    engine.report();
    expect(await screens(tester), ['/photo 126']);
  });

  testWidgets('a navigator inside another, which comes with the screen, has no beginning of its own', (tester) async {
    final inner = FitaNavigatorObserver();
    final engine = await open(
      tester,
      app: MaterialApp(
        navigatorKey: navigator,
        navigatorObservers: [Fita.observer],
        initialRoute: '/home',
        onGenerateInitialRoutes: (name) => [page(RouteSettings(name: name))],
        onGenerateRoute: (settings) => MaterialPageRoute<void>(
          settings: settings,
          builder: (_) => Navigator(
            observers: [inner],
            onGenerateRoute: (_) => page(const RouteSettings(name: '/inside')),
          ),
        ),
      ),
    );
    await go(engine, (it) => it.pushNamed('/tabs'));
    engine.report();
    expect(await screens(tester), ['/tabs 110']);
  });

  testWidgets('pages that a build changes with no router above: when it began is not known', (tester) async {
    final pages = ValueNotifier<List<String>>(['/home']);
    final engine = await open(
      tester,
      app: MaterialApp(
        home: ValueListenableBuilder<List<String>>(
          valueListenable: pages,
          builder: (_, names, _) => Navigator(
            key: navigator,
            observers: [Fita.observer],
            pages: [
              for (final name in names) MaterialPage<void>(key: ValueKey(name), name: name, child: const Text('x')),
            ],
            onDidRemovePage: (_) {},
          ),
        ),
      ),
    );
    pages.value = ['/home', '/checkout'];
    await engine.frame();
    // but an imperative navigation on top of them has one
    await go(engine, (it) => it.push(page(const RouteSettings(name: '/help'))));
    engine.report();
    expect(await screens(tester), ['/help 110']);
  });

  group('a Router', () {
    late Go go;
    setUp(() => go = Go());

    Future<Engine> openRouter(WidgetTester tester) => open(tester, app: MaterialApp.router(routerConfig: go));

    testWidgets('go, push, replacing the page and going back up', (tester) async {
      final engine = await openRouter(tester);
      go.go(['/checkout']);
      await shows(engine);
      go.go(['/checkout', '/order/8123']);
      await shows(engine);
      go.go(['/checkout']);
      await shows(engine);
      engine.report();
      expect(await screens(tester), ['/checkout 110', '/order/:id 110', '/checkout 110']);
    });

    testWidgets('a redirect is part of the wait, and the page it leads to is the one', (tester) async {
      final engine = await openRouter(tester);
      go.redirect = (_) async => ['/login'];
      go.go(['/account']);
      await shows(engine);
      engine.report();
      expect(await screens(tester), ['/login 110']);
    });

    testWidgets('an answer that takes longer than a frame may be to a question to the user: nothing', (tester) async {
      final engine = await openRouter(tester);
      go.redirect = (pages) => Future.delayed(const Duration(seconds: 2), () => pages);
      go.go(['/account']);
      await shows(engine);
      await engine.frame(after: const Duration(seconds: 2));
      await engine.frame();
      expect(find.text('/account'), findsOneWidget);
      engine.report();
      expect(await screens(tester), isEmpty);
    });

    testWidgets('one refused, or to where the app already is, leaves nothing for the next page', (tester) async {
      final engine = await openRouter(tester);
      go.go(['/home']);
      await shows(engine);
      clock += const Duration(seconds: 3);
      // another page, that no navigation asked for (the end of an `onExit`)
      go.delegate.show(['/home', '/late']);
      await shows(engine);
      go.go(['/checkout']);
      await shows(engine);
      engine.report();
      expect(await screens(tester), ['/checkout 110']);
    });

    testWidgets('two in a row before anything is drawn are one wait', (tester) async {
      final engine = await openRouter(tester);
      go.go(['/a']);
      clock += const Duration(milliseconds: 40);
      go.go(['/b']);
      await shows(engine);
      engine.report();
      expect(await screens(tester), ['/b 150']);
    });

    testWidgets('the back button: from the button', (tester) async {
      final engine = await openRouter(tester);
      go.go(['/home', '/checkout']);
      await shows(engine);
      await engine.frame(after: const Duration(seconds: 1));
      await tester.binding.handlePopRoute();
      await shows(engine);
      engine.report();
      expect(await screens(tester), ['/checkout 110', '/home 110']);
    });

    testWidgets('a shell: the page inside is the one, on the first time in and between its pages', (tester) async {
      final engine = await openRouter(tester);
      go.go(['shell:/feed']);
      await shows(engine);
      go.go(['shell:/search']);
      await shows(engine);
      engine.report();
      expect(await screens(tester), ['/feed 110', '/search 110']);
    });

    testWidgets('tabs: the first time in one counts, back to one that was there does not, nor one built ahead', (
      tester,
    ) async {
      final engine = await openRouter(tester);
      go.go(['tabs:0:/feed']);
      await shows(engine);
      go.go(['tabs:1:/search']);
      await shows(engine);
      go.go(['tabs:0:/feed']);
      await shows(engine);
      engine.report();
      expect(await screens(tester), ['/feed 110', '/search 110']);
    });

    testWidgets('a tab built ahead of time, off the screen, does not take the place of the one on it', (tester) async {
      final engine = await openRouter(tester);
      go.go(['ahead:/feed:/search']);
      await shows(engine);
      engine.report();
      expect(await screens(tester), ['/feed 110']);
    });

    testWidgets('one that begins with the app off the screen has more than the page in its time', (tester) async {
      final engine = await openRouter(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      go.go(['/checkout']);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await shows(engine);
      engine.report();
      expect(await screens(tester), isEmpty);
    });

    testWidgets('a router that is gone is let go, and with traces off none is watched', (tester) async {
      await openRouter(tester);
      expect(go.provider.listeners, 2);
      await tester.pumpWidget(const SizedBox());
      for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      expect(go.provider.listeners, 0);
      for (final state in [AppLifecycleState.inactive, AppLifecycleState.resumed]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      Fita.consent(false);
      await tester.pumpWidget(MaterialApp.router(routerConfig: go));
      expect(go.provider.listeners, 1);
      await screens(tester);
    });
  });

  testWidgets('dragging a page away: the one under it was already there', (tester) async {
    final engine = await open(tester);
    await go(engine, (it) => it.pushNamed('/checkout'));
    await engine.frame(after: const Duration(seconds: 1));
    navigator.currentState!.didStartUserGesture();
    await go(engine, (it) => it.pop());
    navigator.currentState!.didStopUserGesture();
    engine.report();
    expect(await screens(tester), ['/checkout 110']);
  });

  testWidgets('without consent, or named by hand, nothing', (tester) async {
    final engine = await open(tester);
    Fita.screen('by-hand');
    await engine.frame();
    Fita.consent(false);
    await go(engine, (it) => it.pushNamed('/checkout'));
    engine.report();
    expect(await screens(tester), isEmpty);
  });

  testWidgets('an app the SDK does not reach goes on navigating', (tester) async {
    final engine = Engine(tester);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        navigatorObservers: [Fita.observer],
        initialRoute: '/home',
        onGenerateInitialRoutes: (name) => [page(RouteSettings(name: name))],
        onGenerateRoute: page,
      ),
    );
    unawaited(navigator.currentState!.pushNamed('/checkout'));
    await engine.frame();
    navigator.currentState!.pop();
    await engine.frame();
    expect(engine.isListenedTo, isFalse);
    expect(tester.takeException(), isNull);
  });
}
