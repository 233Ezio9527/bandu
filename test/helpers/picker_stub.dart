import 'package:file_picker/file_picker.dart';

/// Returns supplied synthetic files, without invoking a system picker.
class FixturePicker extends FilePicker {
  FixturePicker(this.files);
  final List<PlatformFile> files;
  bool? multipleSeen, withDataSeen, readStreamSeen;
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = false,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    multipleSeen = allowMultiple;
    withDataSeen = withData;
    readStreamSeen = withReadStream;
    return FilePickerResult(files);
  }
}
