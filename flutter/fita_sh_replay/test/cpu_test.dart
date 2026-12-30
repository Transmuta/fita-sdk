import 'dart:io';

import 'package:fita_sh_replay/src/cpu.dart';
import 'package:fita_sh_replay/src/events.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('what is measured is the work, and not the wait', () {
    var from = cpu();
    sleep(const Duration(milliseconds: 300));
    expect(cpu() - from, lessThan(50));
    from = cpu();
    final watch = Stopwatch()..start();
    var n = 0;
    while (watch.elapsedMilliseconds < 300) {
      n++;
    }
    expect(n, greaterThan(0));
    // less than the 300, in a machine that is busy
    expect(cpu() - from, inInclusiveRange(20, 1000));
  });

  test('packing says what it took, and not what the isolate waited for', () async {
    final chunk = <String, Object?>{'events': List.generate(20000, (i) => 'event $i')};
    final (:body, :ms) = await pack(chunk);
    expect(body, packNow(chunk));
    expect(ms, inExclusiveRange(0, 2000));
  });
}
