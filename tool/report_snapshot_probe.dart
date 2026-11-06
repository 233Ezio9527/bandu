import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/reports/snapshot_writer.dart';

Future<void> main(List<String> args) async {
  if (args.length != 2) {
    throw ArgumentError('Provide a JSON-lines snapshot and a new PDF filename');
  }
  final target = File(args[1]);
  if (await target.exists()) {
    throw StateError('Existing evidence must not be overwritten');
  }
  await target.parent.create(recursive: true);
  final font = await File('assets/fonts/BanduReportSC-Regular.ttf')
      .readAsBytes();
  final output = await writeReportSnapshot(
    File(args[0]),
    target,
    pdf: true,
    font: font,
  );
  stdout.writeln(
    jsonEncode({'path': output.path, 'bytes': await output.length()}),
  );
}
