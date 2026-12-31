# fita_sh_replay

The session recording of [Fita](https://fita.sh) for Flutter: a visit as a film. It shows the shapes of each screen, where the user touched, which screens they went through and when an error happened. On Android and iOS; anywhere else, `install` returns `false` and nothing happens.

```sh
flutter pub add 'fita_sh:>=0.2.0 <0.3.0' 'fita_sh_replay:>=0.2.0 <0.3.0'
```

```dart
Future<void> main() async {
  await Fita.init(
    key: 'fita_br_pub_…',
    appRunner: () {
      FitaReplay.install();
      runApp(const ShopApp());
    },
  );
}
```

It is a package of its own: an app that doesn't record doesn't carry it.

**It is off until you turn it on in Fita,** in the settings of the project, where you also choose the share of the visits, whether the ones with an error always go, only on Wi-Fi, and which screens. The code can only take away: `FitaReplay.ignoreScreens(['/pin', '/account/*'])` before `install`, and `FitaReplay.off()`. In development nothing is recorded.

The visit, the user, the name of the screen and the clock are the ones of `fita_sh`: with `Fita.observer` on the `Navigator`, or `Fita.screen('/search')`, the recording changes screens with the rest.

## What the picture has

It is not a copy of the screen with parts of it covered: the SDK draws it from the place of each thing in Flutter's own tree, as flat blocks. No text, image or icon is in it, except in a piece you choose to show (below).

- A text is a bar for each line, in grey or in one of six colours, and its width goes in steps of about seven characters: a short code and a longer one look the same. An image is a rectangle of its average colour. A background has the colour the app gave it.
- What is typed is always the same grey, whatever is in it. So are a platform view (`WebView`, a map), a `Texture` (a video, the camera) and the place of the keyboard.
- What the user picks is grey too, with the options next to it, because the colour of an option says which one it was: `Checkbox`, `Radio`, `Switch`, `Slider`, the chips, `SegmentedButton`, a wheel, a calendar, a list where one is `selected`. Except for the wheel, they are known by their semantics, so a control of your own is recognized when it has `Semantics(checked: …)`, `toggled`, `selected` or `slider`. A touch on one of them is not told. Only a tab shows which one is open, and only when it is one: `TabBar`, `NavigationBar`, `BottomNavigationBar`, `NavigationRail`, `CupertinoTabBar`, or what has `Semantics(role: SemanticsRole.tab)`. A row of buttons at the bottom of the screen is not. In an app built with `--obfuscate`, `BottomNavigationBar`, `NavigationRail` and `CupertinoTabBar` can't be recognized and are covered.
- An option of your own that only has colours to say it was picked is guessed: things to touch, side by side, of the same height, that don't all look the same (background, border, opacity, and the colour of the text when there is only one) are all covered. Two buttons of different colours are covered as well, and a touch on them is not told: nothing tells them from two answers.
- What the app changes somewhere else because of the answer (the colour of the whole card, another image) is not recognized, nor is an option that only swaps one icon for another, or a slider of your own without semantics: put a `FitaCover` around it.
- A `CustomPaint`, and what the SDK doesn't know, is one block in a shade of what is behind it.
- Dialogs, menus, bottom sheets and everything else in the `Overlay` are recorded with the same rules. What the system itself opens over Flutter (a native dialog, another activity or view controller, the menu over a selected text on iOS) is not in the picture: what is under it is. On Android, a window with `FLAG_SECURE` is one dark block; iOS has nothing like it, so a screen that can't be recorded goes in `ignoreScreens`.

**Where the user touched** goes as a place on the screen, with no name of a button. A touch on a key with a single character, on a keypad the app draws, on a platform view or on a large drawing doesn't go, nor one on a protected window. One on the system's keyboard never reaches the SDK.

**To show a piece as it is,** say so, only for what is the same for every user. `FitaCover` does the opposite: that piece is one grey block, with not even its shapes, also inside a `FitaShow`.

```dart
FitaShow(child: Image.asset('assets/banner.png'))
FitaCover(child: PlanCard(plan: user.plan))
```

The fields, the options and the drawings inside a `FitaShow` stay covered, and what is over it covers it.

## What it costs

At most one picture a second, and none while the screen stands still. It measures the processor time it uses, takes fewer pictures on a slow device, on battery saver (Low Power Mode) or a warm one, none on a hot one, and stops for that visit if it is still too much. A visit is recorded for up to one hour.

On iOS it has a budget of 40 ms of work in each second, 4 of them on the thread that draws the app: reading the tree, drawing, encoding and packing count, on every thread, and also what no picture came of. What Dart can't measure, which is keeping and sending a chunk, counts as 10 ms, a guess meant to be too much. The next picture waits until what was spent is paid.

Only the reading of the tree is on the thread that draws the app, right after a frame is handed over. The blocks are drawn and made into a WebP (a JPEG on iOS, which has no encoder for WebP) by the native side, on a thread of its own, and the JSON and the gzip of a chunk are in an isolate. Measured in a release build, on an Android emulator (a phone will differ, and nothing was measured on iOS yet), the medians of two runs:

| | On the app's thread | Elsewhere |
|---|---|---|
| Reading the tree, for a list with 47 blocks | 0.3 to 0.4 ms | |
| The same, when a list or a bar that says what is `selected` has just appeared | 1.4 ms | |
| Asking for the drawing | 0.10 ms | |
| Drawing and WebP | | 41 to 55 ms |
| JSON and gzip of the largest chunk | less than 0.1 ms | 3.8 to 5.2 ms |

That is why each part is where it is: the WebP would cost the app three frames or more, and a chunk, 4 to 5 ms of one, which has 16.7 ms at 60 Hz and 8.3 ms at 120 Hz.

What was recorded waits with the rest of what `fita_sh` sends, in the same 5 MB, and never takes the place of an error. A chunk has up to 10 seconds, and is in memory until then: if native code takes the app down, that one is lost. On Android, Wi-Fi only needs the app to have `ACCESS_NETWORK_STATE`; without it, the SDK can't tell, and nothing goes.

**Consent:** without it nothing is recorded, not even in memory, and `Fita.consent(false)` deletes what was not sent.
