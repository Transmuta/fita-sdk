# @fita-sh/react-native-replay

Session recording for the [Fita](https://fita.sh) React Native SDK, on Android (8 or later) and iOS (15.1 or later): a visit becomes a film of the shapes of each screen, where the user touched, which screens they went through and when an error happened.

```sh
npm install @fita-sh/react-native@~0.2.0 @fita-sh/react-native-replay@~0.2.0
```

```js
import { fita } from '@fita-sh/react-native';
import { replay } from '@fita-sh/react-native-replay';

fita.init({ key: 'fita_br_pub_…', navigation: navigationRef, replay: replay() });
```

Then build the app again (on iOS, after `pod install`): the pictures are taken by native code. An app without this package has nothing of the recording in it.

- **It is off until you turn it on in Fita,** in the settings of the project, where you also choose the share of the visits, whether the ones with an error always go, only on Wi-Fi, and which screens. The code can only take away: `replay({ ignoreScreens: ['/Pin', '/account/*'] })`, with the names Fita shows, or `replay: false`. With `env: 'development'` nothing is recorded, so neither are the dev menu and the error screens of React Native.
- **It is the same visit** as the rest of what the SDK sends: the same user, screens (React Navigation's, or `fita.screen`) and errors. Before the first screen has a name, nothing is recorded.
- **Consent:** without it nothing is recorded, not even in memory. `fita.consent(false)` stops it at once and deletes what was not sent, and `fita.close()` stops it.

## What is in a picture

It is not a copy of the screen with parts of it covered: the SDK draws flat blocks from the place of each view, so no text, image or icon is in it, except in a piece you choose to show.

- **A text** is a bar for each line, and its width goes in steps of about seven characters. **An image** is a rectangle of its average colour.
- **A `TextInput`**, whatever is in it, a `WebView`, a map, a video and the place of the keyboard are always the same grey.
- **What the user picks** is that grey too, chosen or not, and a touch on it is not told. The SDK knows it by what you already say for a screen reader: `role` or `accessibilityRole` (`radio`, `checkbox`, `switch`, `togglebutton`, `combobox`, `slider`, `adjustable`, `spinbutton`, `option`, `progressbar`), and `checked` or `selected` in `accessibilityState` (or `aria-checked`, `aria-selected`), also when it is `false` (on iOS, React Native does not say a `selected: false`: see below). `Switch` and the native pickers need nothing. Only a row of `role="tab"` from side to side of the screen shows which tab is open.
- **What only has colours to say it was picked** is guessed: things to press, close to each other, of about the same height, that do not all look the same (background, border, opacity) are all covered. Two buttons of different colours are covered as well, and a touch on them is not told: nothing tells them from two answers. A box or an icon of up to 32 points inside something to press is covered too.
- **The guess has limits.** An option that changes something else (a "✓" that appears, the colour of a view deep inside it, a picture), or whose selected one is alone in its parent next to other things, is not recognized, and the touch on it is told. Give it a `role` or an `accessibilityState`, which also helps who uses a screen reader, or cover the whole group. On a plain `View`, add `accessible` as well: with only a `role`, React Native may leave the view out of the screen. On iOS, a `selected: false` is the same as saying nothing: something to turn on and off that stands alone needs the `role`, or `checked`.
- **Where the user touched** goes as a place on the screen, with no name. Not on a key with a single character, on a keypad the app draws, nor on what is covered with `fita-cover`. Inside a `Modal`, it is told like anywhere else.

## To show a piece, or to cover it

```jsx
<View nativeID="fita-show">…</View>   // as it is on the screen: only for what is the same for every user
<View nativeID="fita-cover">…</View>  // one grey block, with not even its shapes
```

`id` does the same as `nativeID`. `testID="fita-cover"` covers too, but `testID="fita-show"` shows nothing: React Native takes what is in a view that only has a `testID` out of it, and the SDK can't tell it from what is next to it. Put it on a view, and not on a `Text` inside another `Text`, which is no view.

In a piece that shows, fields, what is picked and a `fita-cover` stay covered, and so does the whole piece while anything on the screen moves, or when a view of another library may draw over it.

## What it costs

At most one picture a second, and none while the screen stands still. The views are read on the main thread, and the rest happens on another one with a low priority, none of it on JavaScript's. It slows down by itself on a slow or warm device, and stops for that visit if it is still too much. The native SDK keeps and sends the recording in its own queue (up to 5 MB on the device, apart from the JavaScript one), after everything else that it has to send. The rest is in the README of the native SDKs this package uses: [Android](https://github.com/Transmuta/fita-sdk/blob/main/android/README.md#session-recording) (`sh.fita:fita-android-replay`) and [iOS](https://github.com/Transmuta/fita-sdk/blob/main/swift/README.md#session-recording) (`FitaReplay`).

It needs React Native 0.76 or later, with the New Architecture, like `@fita-sh/react-native`.
