import 'dart:io';

import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final mode in ['success', 'cancel', 'writer error', 'parser error']) {
    test(
      'producer is joined before $mode returns and source can be removed immediately',
      () async {
        final temp = await Directory.systemTemp.createTemp(
          'bandu-ingest-join-',
        );
        final file = File('${temp.path}/fixture.txt');
        try {
          if (mode == 'parser error') {
            await file.writeAsBytes([65, 255]);
          } else {
            await file.writeAsString('正文内容\n' * 50000);
          }
          var batches = 0;
          final job = IngestJob();
          final result = job.run(file.path, (blocks) async {
            batches++;
            if (mode == 'writer error') {
              throw StateError('synthetic writer failure');
            }
            if (mode == 'cancel') job.cancel();
          }, (_) {});
          if (mode == 'success') {
            expect((await result).units, 250000);
            expect(batches, greaterThan(1));
          } else {
            await expectLater(
              result,
              mode == 'cancel'
                  ? throwsA(isA<ImportCancelled>())
                  : mode == 'parser error'
                  ? throwsFormatException
                  : throwsStateError,
            );
          }
          // No delays or retries: Windows rejects deletion if the producer still
          // owns its read handle. All receive ports have also been closed by run.
          await file.delete();
          expect(await file.exists(), false);
        } finally {
          if (!temp.path
              .split(Platform.pathSeparator)
              .last
              .startsWith('bandu-ingest-join-')) {
            throw StateError('Unexpected fixture root');
          }
          await temp.delete(recursive: true);
        }
      },
    );
  }
}
