import 'dart:ui' show FrameTiming;

import 'package:bandu_reader/diagnostics/ordinary_performance.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('ordinary startup and renderer switches do not create performance observers', () async {
    expect(await OrdinaryPerformance.open(const []), isNull);
    expect(await OrdinaryPerformance.open(const ['--renderer=skia']), isNull);
    expect(OrdinaryPerformance.current, isNull);
  });

  test('incomplete arguments cannot enable the native observer', () async {
    for (final args in [
      [
        '--ordinary-perf-root',
        'D:/codex-toolchains/benchmarks/bandu-perf-v058-missing',
      ],
      ['--ordinary-perf-run', 'guard'],
      ['--ordinary-perf-unknown'],
      ['--ordinary-perf-run=guard'],
      [
        '--ordinary-perf-root=D:/codex-toolchains/benchmarks/bandu-perf-v058-missing',
      ],
      [
        '--ordinary-perf-root=D:/codex-toolchains/benchmarks/bandu-perf-v058-missing',
        '--ordinary-perf-run=guard',
        '--ordinary-perf-run=duplicate',
      ],
      [
        '--ordinary-perf-root=D:/codex-toolchains/benchmarks/bandu-perf-v058-missing',
        '--ordinary-perf-run=guard',
        '--ordinary-perf-unknown',
      ],
    ]) {
      await expectLater(OrdinaryPerformance.open(args), throwsStateError);
      expect(OrdinaryPerformance.current, isNull);
    }
  });

  test('outside/traversing roots and unsafe run IDs reject before any filesystem access', () async {
    for (final root in [
      'C:/ordinary-perf-guard-must-never-be-read',
      'D:/outside-owned-benchmarks-must-never-be-read',
      'D:/codex-toolchains/benchmarks/bandu-perf-v058-safe/../../outside',
    ]) {
      // These nonexistent paths must produce the explicit guard StateError,
      // rather than a FileSystemException from resolving any user directory.
      await expectLater(
        OrdinaryPerformance.open([
          '--ordinary-perf-root=$root',
          '--ordinary-perf-run=guard',
        ]),
        throwsStateError,
      );
      expect(OrdinaryPerformance.current, isNull);
    }
    await expectLater(
      OrdinaryPerformance.open(const [
        '--ordinary-perf-root=D:/codex-toolchains/benchmarks/bandu-perf-v058-missing',
        '--ordinary-perf-run=../escape',
      ]),
      throwsStateError,
    );
    expect(OrdinaryPerformance.current, isNull);
  });

  test(
    'unknown or repeated passive modes reject before owned-root access',
    () async {
      const base = [
        '--ordinary-perf-root=D:/codex-toolchains/benchmarks/bandu-perf-v058-missing',
        '--ordinary-perf-run=guard',
      ];
      for (final modes in [
        ['--ordinary-perf-mode=unknown'],
        ['--ordinary-perf-mode='],
        ['--ordinary-perf-mode=cadence', '--ordinary-perf-mode=boundary'],
        ['--ordinary-perf-mode=cadence', '--ordinary-perf-unrecognized=true'],
      ]) {
        await expectLater(
          OrdinaryPerformance.open([...base, ...modes]),
          throwsStateError,
        );
        expect(OrdinaryPerformance.current, isNull);
      }
    },
  );

  FrameTiming timing(int number) => FrameTiming(
    vsyncStart: number * 100,
    buildStart: number * 100 + 1,
    buildFinish: number * 100 + 2,
    rasterStart: number * 100 + 3,
    rasterFinish: number * 100 + 4,
    rasterFinishWallTime: number * 100 + 5,
    frameNumber: number,
  );

  test(
    'target raster fence rejects old and newer queued frame completions',
    () async {
      final fence = OrdinaryFrameRasterFence();
      var completed = false;
      final target = fence.waitFor(40).then((result) {
        completed = true;
        return result;
      });
      fence.add(timing(39));
      fence.add(timing(41));
      await Future<void>.delayed(Duration.zero);
      expect(completed, isFalse);
      final exact = timing(40);
      fence.add(exact);
      expect(await target, same(exact));
      expect(completed, isTrue);
    },
  );

  test('target raster fence accepts already reported exact scene', () async {
    final fence = OrdinaryFrameRasterFence();
    final exact = timing(52);
    fence.add(exact);
    fence.add(timing(53));
    expect(await fence.waitFor(52), same(exact));
  });

  test('target raster fence refuses fabricated unknown frame number', () async {
    await expectLater(OrdinaryFrameRasterFence().waitFor(-1), throwsStateError);
  });
}
