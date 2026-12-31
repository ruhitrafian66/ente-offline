// Offline fork: the "Convert to JPG and MP4" tool, without the device parts.
//
// Every image becomes a JPG and every video an MP4, in place: the new file
// takes the place of the original, and there is no copy in the trash. So each
// result is checked before the original changes, and [InPlaceReplacer] keeps a
// safety copy until the new file is complete.
//
// This file must stay free of Flutter, plugin and app imports so that the unit
// tests can run it in isolation. The decoders and FFmpeg are behind
// [ConvertTools].

import "dart:io";
import "dart:isolate";
import "dart:typed_data";

import "package:path/path.dart" as p;
import "package:photos/services/format_convert/image_facts.dart";
import "package:photos/services/format_convert/in_place_replacer.dart";
import "package:photos/services/format_convert/picture_check.dart";
import "package:photos/services/format_convert/video_remux.dart";
import "package:photos/services/image_compress_core.dart"
    show jpegWithExifSegments, sniffImageFormat;

/// The JPEG qualities, lowest first. The first one that reaches [kConvertMinPsnr] is
/// used, else the last one.
const kConvertQualities = [95, 98, 100];

/// A difference of 45 dB is about 1.4 steps of 255 on average. It is not
/// visible, also when the picture is enlarged.
const kConvertMinPsnr = 45.0;

const _jpgExtensions = {".jpg", ".jpeg", ".jpe", ".jfif"};

/// A media file on the device.
class ConvertSource {
  final String id;
  final String path;
  final bool isVideo;

  const ConvertSource({
    required this.id,
    required this.path,
    required this.isVideo,
  });
}

/// A file that is not a JPG or an MP4 yet.
class ConvertItem {
  final ConvertSource source;

  /// For example "HEIF" or "MOV".
  final String format;
  final int sizeBytes;

  /// The data is a JPG or an MP4 already, only the name is wrong.
  final bool isRenameOnly;
  final ConvertSkip? skip;
  final bool hasExtraData;

  const ConvertItem({
    required this.source,
    required this.format,
    required this.sizeBytes,
    this.isRenameOnly = false,
    this.skip,
    this.hasExtraData = false,
  });

  /// Why the tool leaves the file alone, or null.
  ConvertSkip? skipFor({required bool dropExtraData}) =>
      skip ?? (hasExtraData && !dropExtraData ? ConvertSkip.extraData : null);
}

/// Examines files in this isolate. A file that needs no work is not in the
/// result. The codecs of a video are not examined here.
List<ConvertItem> scanSourcesSync(List<ConvertSource> sources) {
  final items = <ConvertItem>[];
  for (final source in sources) {
    try {
      final item = _scanSync(source);
      if (item != null) items.add(item);
    } on FileSystemException {
      items.add(
        ConvertItem(
          source: source,
          format: "unknown",
          sizeBytes: 0,
          skip: ConvertSkip.unreadable,
        ),
      );
    }
  }
  return items;
}

/// True for the "Android" folder of the storage, for example the media folder
/// of a messenger. That app finds its files by name, so a rename would break
/// its chats.
bool isOtherAppPath(String path) =>
    RegExp(r"^/storage/(emulated/\d+|[^/]+)/Android/").hasMatch(path);

bool _isWantedName(ConvertSource source) {
  final extension = p.extension(source.path).toLowerCase();
  return source.isVideo
      ? extension == ".mp4"
      : _jpgExtensions.contains(extension);
}

ConvertItem? _scanSync(ConvertSource source) {
  if (isOtherAppPath(source.path)) {
    return _isWantedName(source)
        ? null
        : ConvertItem(
            source: source,
            format: p.extension(source.path).toLowerCase(),
            sizeBytes: File(source.path).lengthSync(),
            skip: ConvertSkip.otherApp,
          );
  }
  final file = File(source.path);
  final Uint8List start;
  final opened = file.openSync();
  try {
    start = opened.readSync(512);
  } finally {
    opened.closeSync();
  }
  final size = file.lengthSync();

  if (source.isVideo) {
    final container = sniffVideoContainer(start);
    if (container == "MP4" && _isWantedName(source)) return null;
    return ConvertItem(
      source: source,
      format: container ?? "unknown",
      sizeBytes: size,
      isRenameOnly: container == "MP4",
      skip: container == null ? ConvertSkip.unknownFormat : null,
    );
  }

  if (sniffImageFormat(start) == "JPG") {
    if (_isWantedName(source)) return null;
    return ConvertItem(
      source: source,
      format: "JPG",
      sizeBytes: size,
      isRenameOnly: true,
    );
  }
  final facts = inspectImage(file.readAsBytesSync(), path: source.path);
  return ConvertItem(
    source: source,
    format: facts.format,
    sizeBytes: size,
    skip: facts.skip,
    hasExtraData: facts.hasExtraData,
  );
}

class EncodedJpeg {
  final Uint8List bytes;
  final int quality;
  final double psnr;

  const EncodedJpeg({
    required this.bytes,
    required this.quality,
    required this.psnr,
  });
}

abstract class ConvertTools {
  /// The upright picture at [path] as a JPEG with no metadata. Null when the
  /// picture has transparent pixels.
  Future<EncodedJpeg?> encodeJpeg(String path, {required bool isDisplayP3});

  /// Decodes the file with the decoder of the device, which is not the one
  /// that made the JPEG. Throws when it cannot.
  Future<CheckPicture> decodeForCheck(String path);

  /// The ffprobe JSON.
  Future<Map<String, dynamic>> probe(String path);

  /// Runs FFmpeg. Throws when it fails.
  Future<void> runFfmpeg(List<String> arguments);

  /// Free storage on the volume of [path].
  Future<int> freeBytes(String path);
}

enum ConvertStatus { converted, renamed, skipped, failed }

class ConvertResult {
  final ConvertItem item;
  final ConvertStatus status;

  /// Where the file is now.
  final String path;
  final int outputBytes;
  final ConvertSkip? skip;
  final String? message;

  /// Images only.
  final int? quality;
  final double? psnr;

  const ConvertResult({
    required this.item,
    required this.status,
    required this.path,
    required this.outputBytes,
    this.skip,
    this.message,
    this.quality,
    this.psnr,
  });

  bool get isChanged =>
      status == ConvertStatus.converted || status == ConvertStatus.renamed;
}

class _Skipped implements Exception {
  final ConvertSkip reason;

  const _Skipped(this.reason);
}

class FormatConverter {
  final ConvertTools tools;

  /// A private folder of the app, for the safety copy and the new file.
  final Directory workFolder;

  FormatConverter({required this.tools, required this.workFolder});

  File get _output => File(p.join(workFolder.path, "output.tmp"));

  File get _hashes => File(p.join(workFolder.path, "hashes.tmp"));

  /// Converts one file in place. Never throws: a file that fails keeps its
  /// content and its name.
  Future<ConvertResult> convert(
    ConvertItem item, {
    required DateTime captureTime,
    required bool dropExtraData,
  }) async {
    final path = item.source.path;
    ConvertResult unchanged(
      ConvertStatus status, {
      ConvertSkip? skip,
      String? message,
    }) => ConvertResult(
      item: item,
      status: status,
      path: path,
      outputBytes: item.sizeBytes,
      skip: skip,
      message: message,
    );

    try {
      final skip = item.skipFor(dropExtraData: dropExtraData);
      if (skip != null) return unchanged(ConvertStatus.skipped, skip: skip);
      await workFolder.create(recursive: true);
      final extension = item.source.isVideo ? ".mp4" : ".jpg";
      if (item.isRenameOnly) {
        final target = freeTargetSync(path, extension);
        await File(path).rename(target);
        return ConvertResult(
          item: item,
          status: ConvertStatus.renamed,
          path: target,
          outputBytes: item.sizeBytes,
        );
      }

      final stamp = SourceStamp.ofSync(path);
      EncodedJpeg? jpeg;
      if (item.source.isVideo) {
        await _writeMp4(path, stamp.length, captureTime);
      } else {
        jpeg = await _writeJpeg(path, captureTime, dropExtraData);
      }

      final outputBytes = await _output.length();
      // The safety copy, and the growth of the file itself.
      await _requireSpace(path, stamp.length + outputBytes);
      final target = freeTargetSync(path, extension);
      final folder = workFolder;
      final output = _output.path;
      await Isolate.run(
        () => InPlaceReplacer(folder).replaceSync(
          source: path,
          target: target,
          newContent: output,
          stamp: stamp,
        ),
      );
      return ConvertResult(
        item: item,
        status: ConvertStatus.converted,
        path: target,
        outputBytes: outputBytes,
        quality: jpeg?.quality,
        psnr: jpeg?.psnr,
      );
    } on _Skipped catch (e) {
      return unchanged(ConvertStatus.skipped, skip: e.reason);
    } catch (e) {
      return unchanged(ConvertStatus.failed, message: "$e");
    } finally {
      for (final file in [_output, _hashes]) {
        try {
          if (await file.exists()) await file.delete();
        } on FileSystemException {
          // The next file writes over it.
        }
      }
    }
  }

  Future<void> _requireSpace(String path, int bytes) async {
    const reserve = 200 * 1024 * 1024;
    if (await tools.freeBytes(path) < bytes + reserve) {
      throw const ReplaceException("Not enough free storage");
    }
  }

  Future<EncodedJpeg> _writeJpeg(
    String path,
    DateTime captureTime,
    bool dropExtraData,
  ) async {
    final facts = await Isolate.run(
      () => inspectImage(File(path).readAsBytesSync(), path: path),
    );
    if (facts.skip != null) throw _Skipped(facts.skip!);
    if (facts.hasExtraData && !dropExtraData) {
      throw const _Skipped(ConvertSkip.extraData);
    }
    final segments = jpegMetadataSegments(facts, captureTime);
    if (segments == null) throw const _Skipped(ConvertSkip.metadataTooLarge);

    final encoded = await tools.encodeJpeg(
      path,
      isDisplayP3: facts.isDisplayP3,
    );
    if (encoded == null) throw const _Skipped(ConvertSkip.transparent);
    final jpeg = jpegWithExifSegments(encoded.bytes, segments);
    if (jpeg == null) {
      throw const ReplaceException("The encoder gave no JPG");
    }
    await _output.writeAsBytes(jpeg, flush: true);
    final result = await tools.decodeForCheck(_output.path);
    // Android has no TIFF decoder. For a TIFF only the check in Rust remains.
    if (facts.format != "TIFF") {
      final difference = comparePictures(
        await tools.decodeForCheck(path),
        result,
      );
      if (difference != null) throw ReplaceException(difference);
    }
    return encoded;
  }

  Future<void> _writeMp4(String path, int size, DateTime captureTime) async {
    // The new MP4 and the safety copy, each about as large as the source.
    await _requireSpace(path, size * 2);
    final probe = await tools.probe(path);
    final plan = planVideoRemux(probe);
    if (plan.skip != null) throw _Skipped(plan.skip!);
    await tools.runFfmpeg(
      remuxArguments(
        plan,
        input: path,
        output: _output.path,
        captureTime: captureTime,
      ),
    );
    final location = plan.location;
    if (location != null) {
      final output = _output.path;
      final isAdded = await Isolate.run(
        () => addMp4LocationSync(output, location),
      );
      if (!isAdded) {
        throw const ReplaceException("The position could not be written");
      }
    }
    // Read after the last change, so the check covers the final file.
    final difference = compareRemux(
      probe,
      plan,
      await tools.probe(_output.path),
    );
    if (difference != null) throw ReplaceException(difference);
    if (!await _hasSameStreams(path, plan, decode: false) &&
        !await _hasSameStreams(path, plan, decode: true)) {
      throw const ReplaceException("The MP4 is not equal to the original");
    }
  }

  Future<bool> _hasSameStreams(
    String path,
    VideoRemuxPlan plan, {
    required bool decode,
  }) async {
    Future<List<String>> hashesOf(String input, List<int> streams) async {
      await tools.runFfmpeg(
        streamHashArguments(
          streams,
          input: input,
          output: _hashes.path,
          decode: decode,
          decodeSound: plan.soundToFlac,
        ),
      );
      return streamHashes(await _hashes.readAsString());
    }

    final before = await hashesOf(path, plan.streams);
    final after = await hashesOf(_output.path, [
      for (var i = 0; i < plan.streams.length; i++) i,
    ]);
    return before.length == plan.streams.length &&
        before.join("\n") == after.join("\n");
  }
}
