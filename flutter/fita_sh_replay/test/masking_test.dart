// What a picture lets be seen. Each screen is put together with two different secrets, or two different answers, and all
// that leaves the device has to be the same: the drawing, and where a touch would be told.

// ignore_for_file: deprecated_member_use (Material in Flutter itself: the package that replaces it is too new)

import 'dart:async';
import 'dart:ui' as ui;

import 'package:fita_sh_replay/fita_sh_replay.dart';
import 'package:fita_sh_replay/src/averages.dart';
import 'package:fita_sh_replay/src/scene.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

Widget page(Widget body) => MaterialApp(
  home: Scaffold(body: Center(child: body)),
);

/// [build] with each answer, and what comes out of each has to be the same.
void sameWith<T>(
  String name,
  List<T> answers,
  Widget Function(T it) build, {
  Future<void> Function(WidgetTester)? act,
}) => testWidgets(name, (tester) async {
  final seen = <String>[];
  for (final each in answers) {
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(build(each));
    if (act != null) await act(tester);
    await tester.pump(const Duration(seconds: 2));
    seen.add(leaves(tester));
  }
  expect(seen.first.split(' ').first.split(',').length, greaterThan(6), reason: 'something has to be drawn');
  for (final other in seen.skip(1)) {
    expect(other, seen.first);
  }
});

void ignored(Object? _) {}

void main() {
  // the test's font has every character as wide as its height
  const secrets = ['471', '826'];
  const yesNo = [true, false];

  group('a text', () {
    sameWith('in every way of writing it', secrets, (it) {
      return page(
        Column(
          children: [
            Text(it),
            Text('Balance\n$it', textAlign: TextAlign.right),
            Text.rich(
              TextSpan(
                text: 'Hi ',
                children: [
                  TextSpan(text: it),
                  const WidgetSpan(child: Icon(Icons.add)),
                ],
              ),
            ),
            SizedBox(width: 300, child: Text(it, textAlign: TextAlign.center)),
            SelectableText(it),
            FilledButton(onPressed: () {}, child: Text(it)),
            ListTile(title: Text(it), subtitle: Text(it)),
            Chip(label: Text(it)),
            Badge(label: Text(it), child: const Icon(Icons.mail)),
            Transform.rotate(angle: 0.3, child: Text(it)),
          ],
        ),
      );
    });

    // in the middle of the page, and not of its own box, which is as wide as the text
    sameWith('that is short does not say its length', ['47', '826'], (it) => page(Text(it)));
    sameWith('that is short, on the left', [
      '47',
      '826',
    ], (it) => page(Align(alignment: Alignment.topLeft, child: Text(it))));
  });

  group('what is typed', () {
    sameWith('in a field', ['', '471', '82605517'], (it) {
      return page(
        Column(
          children: [
            TextField(controller: TextEditingController(text: it)),
            TextField(controller: TextEditingController(text: it), obscureText: true),
            CupertinoTextField(controller: TextEditingController(text: it)),
          ],
        ),
      );
    });

    sameWith('in a piece that shows', secrets, (it) {
      return page(
        FitaShow(
          child: Material(
            child: TextField(controller: TextEditingController(text: it)),
          ),
        ),
      );
    });
  });

  group('what is picked', () {
    sameWith('in the controls', yesNo, (it) {
      return page(
        Column(
          children: [
            Checkbox(value: it, onChanged: ignored),
            CheckboxListTile(value: it, onChanged: ignored, title: const Text('News')),
            Switch(value: it, onChanged: ignored),
            SwitchListTile(value: it, onChanged: ignored, title: const Text('News')),
            CupertinoSwitch(value: it, onChanged: ignored),
            CupertinoCheckbox(value: it, onChanged: ignored),
            ToggleButtons(
              isSelected: [it, !it],
              onPressed: ignored,
              children: const [Icon(Icons.male), Icon(Icons.female)],
            ),
          ],
        ),
      );
    });

    sameWith('in a group', [0, 1, 2], (it) {
      return page(
        Column(
          children: [
            RadioGroup<int>(
              groupValue: it,
              onChanged: ignored,
              child: Column(
                children: [for (var i = 0; i < 3; i++) RadioListTile<int>(value: i, title: Text('Option $i'))],
              ),
            ),
            SegmentedButton<int>(
              segments: [for (var i = 0; i < 3; i++) ButtonSegment(value: i, label: Text('P$i'))],
              selected: {it},
              onSelectionChanged: ignored,
            ),
            CupertinoSegmentedControl<int>(
              children: {for (var i = 0; i < 3; i++) i: Text('C$i')},
              groupValue: it,
              onValueChanged: ignored,
            ),
            CupertinoSlidingSegmentedControl<int>(
              children: {for (var i = 0; i < 3; i++) i: Text('S$i')},
              groupValue: it,
              onValueChanged: ignored,
            ),
          ],
        ),
      );
    });

    sameWith('in the chips', [0, 1, 2], (it) {
      return page(
        Column(
          children: [
            for (var i = 0; i < 3; i++) ...[
              ChoiceChip(label: Text('Size $i'), selected: it == i, onSelected: ignored, showCheckmark: false),
              FilterChip(label: Text('Kind $i'), selected: it == i, onSelected: ignored, showCheckmark: false),
            ],
          ],
        ),
      );
    });

    sameWith('in a list whose rows say which one is selected', [0, 1, 2], (it) {
      return page(
        Column(
          children: [
            for (var i = 0; i < 3; i++)
              ListTile(title: Text('Plan $i'), selected: it == i, selectedTileColor: Colors.amber, onTap: () {}),
          ],
        ),
      );
    });

    sameWith('in the sliders and the wheels', [1, 8], (it) {
      return page(
        Column(
          children: [
            Slider(value: it / 10, onChanged: ignored),
            RangeSlider(values: RangeValues(it / 20, it / 10), onChanged: ignored),
            CupertinoSlider(value: it / 10, onChanged: ignored),
            SizedBox(
              height: 200,
              child: CupertinoPicker(
                itemExtent: 40,
                scrollController: FixedExtentScrollController(initialItem: it),
                onSelectedItemChanged: ignored,
                children: [for (var i = 0; i < 10; i++) Text('$i')],
              ),
            ),
          ],
        ),
      );
    });

    sameWith('in the calendar', [11, 23], (it) {
      return page(
        CalendarDatePicker(
          initialDate: DateTime(2026, 11, it),
          currentDate: DateTime(2026, 11, 2),
          firstDate: DateTime(2026),
          lastDate: DateTime(2027),
          onDateChanged: ignored,
        ),
      );
    });

    sameWith(
      'in the menu of a field',
      [0, 2],
      (it) => page(
        DropdownMenu<int>(
          initialSelection: it,
          dropdownMenuEntries: [for (var i = 0; i < 3; i++) DropdownMenuEntry(value: i, label: 'Bank $i')],
        ),
      ),
      act: (tester) async {
        await tester.tap(find.byType(TextField));
        await tester.pumpAndSettle();
      },
    );

    sameWith('in options of the app itself, which only have colours', [0, 1, 2], (it) {
      Widget option(int i, BoxDecoration Function(bool isPicked) look) => GestureDetector(
        onTap: () {},
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 100),
          width: 90,
          height: 40,
          margin: const EdgeInsets.all(4),
          decoration: look(i == it),
          child: Center(child: Text('Size $i')),
        ),
      );
      return page(
        Column(
          children: [
            Row(
              children: [
                for (var i = 0; i < 3; i++) option(i, (p) => BoxDecoration(color: p ? Colors.blue : Colors.grey)),
              ],
            ),
            const SizedBox(height: 60),
            for (var i = 0; i < 3; i++)
              option(i, (p) => BoxDecoration(border: Border.all(color: p ? Colors.blue : Colors.grey))),
            const SizedBox(height: 60),
            Row(
              children: [
                for (var i = 0; i < 3; i++)
                  InkWell(
                    onTap: () {},
                    child: SizedBox(
                      width: 100,
                      height: 44,
                      child: Text('Plan $i', style: TextStyle(color: i == it ? Colors.blue : Colors.black)),
                    ),
                  ),
              ],
            ),
          ],
        ),
      );
    });

    testWidgets('a list whose rows look the same is told, also with amounts of several colours', (tester) async {
      await tester.pumpWidget(
        page(
          Column(
            children: [
              for (var i = 0; i < 4; i++)
                ListTile(
                  title: Text('Order $i'),
                  trailing: Text('$i,00', style: TextStyle(color: i.isEven ? Colors.red : Colors.green)),
                  onTap: () {},
                ),
            ],
          ),
        ),
      );
      final at = tester.getCenter(find.text('Order 2'));
      expect(readScreen(tester).mayTell(at.dx, at.dy), isTrue);
    });

    testWidgets('a touch on the row of an option is not told either', (tester) async {
      await tester.pumpWidget(page(const CheckboxListTile(value: true, onChanged: ignored, title: Text('News'))));
      final row = tester.getRect(find.byType(CheckboxListTile));
      expect(readScreen(tester).mayTell(row.left + 40, row.center.dy), isFalse);
    });

    testWidgets('the tab in front is marked: it is where the user is, and no answer', (tester) async {
      List<Rect> marks() => [
        for (final b in readScreen(tester).blocks)
          if (b.kind == Kind.mark) b.area,
      ];
      for (final it in [0, 2]) {
        await tester.pumpWidget(
          MaterialApp(
            home: DefaultTabController(
              key: ValueKey(it),
              length: 3,
              initialIndex: it,
              child: Scaffold(
                appBar: AppBar(
                  bottom: const TabBar(
                    tabs: [
                      Tab(text: 'One'),
                      Tab(text: 'Two'),
                      Tab(text: 'Six'),
                    ],
                  ),
                ),
                bottomNavigationBar: BottomNavigationBar(
                  currentIndex: it,
                  items: const [
                    BottomNavigationBarItem(icon: Icon(Icons.home), label: 'Home'),
                    BottomNavigationBarItem(icon: Icon(Icons.search), label: 'Find'),
                    BottomNavigationBarItem(icon: Icon(Icons.person), label: 'Me'),
                  ],
                ),
              ),
            ),
          ),
        );
        expect(marks().map((m) => m.center.dx ~/ (800 / 3)), [it, it]);
      }
    });

    // in every place where a row of tabs could be
    for (final (place, at) in [('bottom', Alignment.bottomCenter), ('top', Alignment.topCenter)]) {
      sameWith('two answers from side to side, at the $place', yesNo, (it) {
        Widget answer(String text, {required bool isIt}) => Expanded(
          child: Semantics(
            selected: isIt,
            button: true,
            child: GestureDetector(
              onTap: () {},
              child: Container(height: 56, color: isIt ? Colors.green : Colors.white, child: Text(text)),
            ),
          ),
        );
        return MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: at,
              child: Row(
                children: [
                  answer('Yes', isIt: it),
                  answer('No', isIt: !it),
                ],
              ),
            ),
          ),
        );
      });
    }

    sameWith('an answer at the end of a rail', yesNo, (it) {
      return MaterialApp(
        home: Scaffold(
          body: NavigationRail(
            selectedIndex: 0,
            destinations: const [
              NavigationRailDestination(icon: Icon(Icons.home), label: Text('Home')),
              NavigationRailDestination(icon: Icon(Icons.person), label: Text('Me')),
            ],
            trailing: Column(
              children: [
                for (final each in yesNo)
                  Semantics(
                    selected: it == each,
                    child: Container(width: 60, height: 40, color: it == each ? Colors.green : Colors.white),
                  ),
              ],
            ),
          ),
        ),
      );
    });

    testWidgets("the tab in front is marked in Flutter's bars that do not say that they have tabs", (tester) async {
      const home = Icon(Icons.home), me = Icon(Icons.person);
      Widget at(Alignment place, Widget bar) => MaterialApp(
        home: Scaffold(
          body: Align(alignment: place, child: bar),
        ),
      );
      for (final (type, build) in <(Type, Widget Function(int))>[
        (
          NavigationRail,
          (it) => at(
            Alignment.topLeft,
            NavigationRail(
              selectedIndex: it,
              destinations: const [
                NavigationRailDestination(icon: home, label: Text('Home')),
                NavigationRailDestination(icon: me, label: Text('Me')),
              ],
            ),
          ),
        ),
        (
          CupertinoTabBar,
          (it) => at(
            Alignment.bottomCenter,
            CupertinoTabBar(
              currentIndex: it,
              items: const [
                BottomNavigationBarItem(icon: home),
                BottomNavigationBarItem(icon: me),
              ],
            ),
          ),
        ),
        (
          NavigationBar,
          (it) => at(
            Alignment.bottomCenter,
            NavigationBar(
              selectedIndex: it,
              destinations: const [
                NavigationDestination(icon: home, label: 'Home'),
                NavigationDestination(icon: me, label: 'Me'),
              ],
            ),
          ),
        ),
      ]) {
        for (final it in [0, 1]) {
          await tester.pumpWidget(const SizedBox());
          await tester.pumpWidget(build(it));
          await tester.pumpAndSettle();
          final blocks = readScreen(tester).blocks;
          final icon = tester.getCenter(find.byIcon(it == 0 ? Icons.home : Icons.person));
          final mark = blocks.where((b) => b.kind == Kind.mark).single.area;
          expect(mark.left < icon.dx && mark.right > icon.dx, isTrue, reason: '$type');
          expect(mark.top, inInclusiveRange(icon.dy, icon.dy + 60), reason: '$type');
          expect(blocks.where((b) => b.kind == Kind.quiet), isEmpty, reason: '$type');
        }
      }
    });

    testWidgets('neither the tabs nor an answer at the bottom take what is over the page with them', (tester) async {
      for (final hasTabs in yesNo) {
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              // the last rows end right above the tabs, and say that they are not selected
              body: ListView(
                children: [
                  for (var i = 0; i < 20; i++)
                    ListTile(title: Text('Row $i'), selected: !hasTabs && i == 9, onTap: () {}),
                ],
              ),
              bottomNavigationBar: hasTabs
                  ? BottomNavigationBar(
                      items: const [
                        BottomNavigationBarItem(icon: Icon(Icons.home), label: 'Home'),
                        BottomNavigationBarItem(icon: Icon(Icons.person), label: 'Me'),
                      ],
                    )
                  : null,
            ),
          ),
        );
        List<Block> read(Kind kind) => [
          for (final b in readScreen(tester).blocks)
            if (b.kind == kind) b,
        ];
        expect(read(Kind.mark), hasLength(hasTabs ? 1 : 0));
        expect(read(Kind.quiet).isEmpty, hasTabs);
        unawaited(
          showDialog<void>(
            context: tester.element(find.text('Row 1')),
            builder: (_) => const AlertDialog(title: Text('Sure?')),
          ),
        );
        await tester.pumpAndSettle();
        final dialog = tester.getRect(find.text('Sure?'));
        expect(read(Kind.background).where((b) => b.colour >>> 24 < 0xff && b.area.width == 800), isNotEmpty);
        expect(read(Kind.ink).where((b) => b.area.overlaps(dialog)), isNotEmpty);
      }
    });
  });

  group('a keypad', () {
    Widget pad(Widget Function(String it) key) => page(
      SizedBox(
        width: 300,
        child: GridView.count(
          crossAxisCount: 3,
          shrinkWrap: true,
          childAspectRatio: 2,
          children: [for (final it in '123456789*0#'.split('')) key(it)],
        ),
      ),
    );

    for (final (name, key) in [
      ('of buttons', (String it) => TextButton(onPressed: () {}, child: Text(it))),
      (
        'of the app itself',
        (String it) => GestureDetector(
          onTap: () {},
          child: Center(child: Text(it)),
        ),
      ),
      ('of drawings', (String it) => InkWell(onTap: () {}, child: const Icon(Icons.circle))),
    ]) {
      testWidgets(name, (tester) async {
        await tester.pumpWidget(pad(key));
        final still = leaves(tester);
        final scene = readScreen(tester);
        final all = tester.getRect(find.byType(GridView));
        for (var i = 0; i < 12; i++) {
          final at = all.topLeft + Offset(50 + i % 3 * 100, 25 + i ~/ 3 * 50);
          expect(scene.mayTell(at.dx, at.dy), isFalse, reason: 'the key $i');
        }
        final finger = await tester.startGesture(all.topLeft + const Offset(50, 25));
        await tester.pump(const Duration(milliseconds: 300));
        expect(leaves(tester), still, reason: 'the one being pressed looks like the others');
        await finger.up();
        await tester.pumpAndSettle();
      });
    }
  });

  group('what is over the page', () {
    Widget opener(void Function(BuildContext context) open) => page(
      Builder(
        builder: (context) => FilledButton(onPressed: () => open(context), child: const Text('Open')),
      ),
    );
    Future<void> tap(WidgetTester tester) async {
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
    }

    sameWith('a dialog', secrets, (it) {
      return opener(
        (context) => unawaited(
          showDialog<void>(
            context: context,
            builder: (_) => AlertDialog(title: Text(it), content: Text('Pay $it?')),
          ),
        ),
      );
    }, act: tap);

    sameWith('a sheet', secrets, (it) {
      return opener(
        (context) => unawaited(
          showModalBottomSheet<void>(
            context: context,
            builder: (_) => ListTile(title: Text(it)),
          ),
        ),
      );
    }, act: tap);

    sameWith('a menu and a toast', secrets, (it) {
      return opener((context) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(it)));
        unawaited(
          showMenu<int>(
            context: context,
            position: RelativeRect.fill,
            items: [PopupMenuItem(value: 1, child: Text(it))],
          ),
        );
      });
    }, act: tap);

    testWidgets('the page under a dialog is darker, and the one under another page is not there', (tester) async {
      await tester.pumpWidget(
        opener((context) {
          unawaited(
            showDialog<void>(
              context: context,
              builder: (_) => const AlertDialog(title: Text('Sure?')),
            ),
          );
        }),
      );
      await tap(tester);
      expect(
        readScreen(
          tester,
        ).blocks.where((b) => b.kind == Kind.background && b.colour >>> 24 < 0xff && b.area.width == 800),
        isNotEmpty,
      );
      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pumpAndSettle();
      final button = tester.getRect(find.byType(FilledButton));
      unawaited(
        tester
            .state<NavigatorState>(find.byType(Navigator))
            .push(MaterialPageRoute<void>(builder: (_) => const Scaffold())),
      );
      await tester.pumpAndSettle();
      expect(readScreen(tester).blocks.where((b) => b.kind == Kind.ink && b.area.overlaps(button)), isEmpty);
    });
  });

  group('what draws itself', () {
    sameWith('is one block', secrets, (it) {
      return page(
        Column(
          children: [
            CustomPaint(size: const Size(200, 100), painter: _Drawing(it)),
            CustomPaint(foregroundPainter: _Drawing(it), child: const SizedBox(width: 200, height: 100)),
            const CircularProgressIndicator(value: 0.4),
          ],
        ),
      );
    });

    sameWith('is covered in a piece that shows', secrets, (it) {
      return page(
        FitaShow(
          child: CustomPaint(size: const Size(200, 100), painter: _Drawing(it)),
        ),
      );
    });

    testWidgets('and a touch on a large one is not told', (tester) async {
      await tester.pumpWidget(page(CustomPaint(size: const Size(200, 100), painter: _Drawing('1'))));
      expect(readScreen(tester).mayTell(400, 300), isFalse);
    });

    testWidgets('what is of the platform is covered whole, and not told', (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        (call) async => call.method == 'create' ? 1 : null,
      );
      await tester.pumpWidget(page(const SizedBox(width: 200, height: 100, child: Texture(textureId: 1))));
      final scene = readScreen(tester);
      expect(scene.blocks.last.kind, Kind.quiet);
      expect(scene.blocks.last.area.size, const Size(200, 100));
      expect(scene.mayTell(400, 300), isFalse);
    });
  });

  group('what the app says', () {
    sameWith('FitaCover hides even the shape', yesNo, (it) {
      Widget card() => FitaCover(
        child: Container(
          width: 200,
          height: 100,
          color: it ? Colors.red : Colors.green,
          child: it ? const Text('Yes') : null,
        ),
      );
      return page(
        Column(
          children: [
            card(),
            FitaShow(child: SizedBox(width: 300, child: card())),
          ],
        ),
      );
    });

    testWidgets('FitaShow is a piece with its own pixels, and what is over it covers it', (tester) async {
      await tester.pumpWidget(
        page(
          const Stack(
            children: [
              FitaShow(
                child: ColoredBox(color: Color(0xff2563eb), child: SizedBox(width: 200, height: 100)),
              ),
              Positioned(left: 10, top: 10, child: Text('12')),
            ],
          ),
        ),
      );
      final blocks = readScreen(tester).blocks;
      final shown = blocks.indexWhere((b) => b.kind == Kind.shown);
      expect(blocks[shown].area.size, const Size(200, 100));
      expect(blocks.last.kind, Kind.ink);
      final image = await tester.runAsync(() => blocks[shown].piece!.pixels(const Rect.fromLTWH(0, 0, 200, 100), 0.5)!);
      expect([image!.width, image.height], [100, 50]);
      image.dispose();
    });
  });

  testWidgets('an image is its average, and until it is known, grey', (tester) async {
    final image = (await tester.runAsync(() => createTestImage(width: 40, height: 40, cache: false)))!;
    var known = 0;
    final averages = Averages(() => known++);
    await tester.pumpWidget(page(RawImage(image: image, width: 100, height: 100)));
    Block read() => readScreen(tester, averages).blocks.lastWhere((b) => b.kind == Kind.image);
    expect(read().colour, 0);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    expect(known, 1);
    read(); // it is transparent: it stays grey, and is not measured again
    expect(known, 1);
    image.dispose();
  });

  testWidgets('the image of a decoration is only looked at when it is already loaded', (tester) async {
    final image = (await tester.runAsync(() => createTestImage(width: 40, height: 40, cache: false)))!;
    final provider = _Loaded(image);
    final averages = Averages(() {});
    await tester.pumpWidget(page(const SizedBox()));
    expect([averages.ofProvider(provider), provider.asked], [0, 0]);
    await tester.pumpWidget(
      page(
        Container(
          width: 100,
          height: 100,
          decoration: BoxDecoration(image: DecorationImage(image: provider)),
        ),
      ),
    );
    await tester.pump();
    readScreen(tester, averages);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    expect(readScreen(tester, averages).blocks.last.kind, Kind.image);
    expect(provider.asked, 1);
  });

  testWidgets('a background has the colour the app gave it, and a gradient, the one in the middle', (tester) async {
    await tester.pumpWidget(
      page(
        const DecoratedBox(
          decoration: BoxDecoration(gradient: LinearGradient(colors: [Color(0xff000000), Color(0xff0000fe)])),
          child: SizedBox(width: 200, height: 100),
        ),
      ),
    );
    expect(readScreen(tester).blocks.last.colour, 0xff00007f);
  });

  testWidgets('a piece of a list that says it is an answer is covered whole', (tester) async {
    await tester.pumpWidget(
      page(
        CustomScrollView(
          slivers: [SliverSemantics(checked: true, sliver: const SliverToBoxAdapter(child: Text('Yes')))],
        ),
      ),
    );
    expect(readScreen(tester).blocks.last.kind, Kind.quiet);
  });

  testWidgets('the keyboard is one block, and what is under it is not told', (tester) async {
    tester.view.viewInsets = const FakeViewPadding(bottom: 600);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpWidget(page(const Text('12')));
    expect(readScreen(tester).blocks.last.area, const Rect.fromLTRB(0, 400, 800, 600));
    expect(readScreen(tester).mayTell(400, 500), isFalse);
  });

  testWidgets('a tree too deep shows nothing of what the app chose to show', (tester) async {
    Widget deep = TextField(controller: TextEditingController(text: '471'));
    for (var i = 0; i < 450; i++) {
      deep = Padding(padding: EdgeInsets.zero, child: deep);
    }
    await tester.pumpWidget(page(FitaShow(child: Material(child: deep))));
    expect(readScreen(tester).blocks.map((b) => b.kind), isNot(contains(Kind.shown)));
  });
}

class _Drawing extends CustomPainter {
  _Drawing(this.text);

  final String text;

  @override
  void paint(Canvas canvas, Size size) {
    TextPainter(
        text: TextSpan(text: text),
        textDirection: TextDirection.ltr,
      )
      ..layout()
      ..paint(canvas, Offset.zero);
  }

  @override
  bool shouldRepaint(_Drawing old) => old.text != text;
}

class _Loaded extends ImageProvider<_Loaded> {
  _Loaded(this.image);

  final ui.Image image;
  int asked = 0;

  @override
  Future<_Loaded> obtainKey(ImageConfiguration configuration) => SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(_Loaded key, ImageDecoderCallback decode) {
    asked++;
    return OneFrameImageStreamCompleter(SynchronousFuture(ImageInfo(image: image.clone())));
  }
}
