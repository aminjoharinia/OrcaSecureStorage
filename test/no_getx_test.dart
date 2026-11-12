import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter_test/flutter_test.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';

// The parts that replaced GetX in 2.5.0: ValueStorage and SaveQueue.
void main() {
  group('SaveQueue', () {
    test('runs jobs one at a time, in order', () async {
      final queue = SaveQueue();
      final log = <String>[];
      Future<void> job(String name) async {
        log.add('$name start');
        await Future<void>.delayed(const Duration(milliseconds: 5));
        log.add('$name end');
      }

      final a = queue.add<void>(() => job('a'));
      final b = queue.add<void>(() => job('b'));
      final c = queue.add<int>(() => 3);
      await Future.wait([a, b]);
      expect(await c, 3);
      expect(log, ['a start', 'a end', 'b start', 'b end']);
    });

    test('a job that throws an Error does not stop the queue', () async {
      final queue = SaveQueue();
      final failed = queue.add<void>(() => throw StateError('boom'));
      final next = queue.add<int>(() async => 1);
      await expectLater(failed, throwsStateError);
      expect(await next, 1);
    });

    test('cancelAllJobs drops jobs not started yet', () async {
      final queue = SaveQueue();
      final gate = Completer<void>();
      var ran = false;
      final running = queue.add<void>(() => gate.future);
      final waiting = queue.add<void>(() => ran = true);
      queue.cancelAllJobs();
      gate.complete();
      await running;
      await Future<void>.delayed(Duration.zero);
      expect(ran, isFalse);
      // Dropped like GetQueue drops them: the future never completes.
      expect(waiting.timeout(const Duration(milliseconds: 20)), throwsA(isA<TimeoutException>()));
      expect(await queue.add<int>(() => 2), 2);
    });
  });

  group('ValueStorage', () {
    test('addListener returns a remover; changeValue notifies', () {
      final subject = ValueStorage<Map<String, dynamic>>({});
      var calls = 0;
      final remove = subject.addListener(() => calls++);
      subject.changeValue('k', 1);
      expect(calls, 1);
      expect(subject.changes, {'k': 1});
      remove();
      subject.changeValue('k', 2);
      expect(calls, 1);
    });

    test('value setter notifies only for a different object', () {
      final subject = ValueStorage<int>(1);
      var calls = 0;
      subject.addListener(() => calls++);
      subject.value = 1;
      expect(calls, 0);
      subject.value = 2;
      expect(calls, 1);
    });

    test('a listener may remove itself while being notified', () {
      final subject = ValueStorage<int>(0);
      var calls = 0;
      late void Function() remove;
      remove = subject.addListener(() {
        calls++;
        remove();
      });
      subject.refresh();
      subject.refresh();
      expect(calls, 1);
    });

    test('is a ValueListenable', () {
      expect(ValueStorage<int>(0), isA<ValueListenable<int?>>());
    });
  });
}
