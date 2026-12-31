// Offline fork: device side of the "Convert to JPG and MP4" tool.
//
// The rules and the safe replacement live in format_convert/. This file
// connects them to MediaStore, the Rust encoder, FFmpeg and the local
// database.

import "dart:async";
import "dart:io";
import "dart:isolate";
import "dart:math" show min;

import "package:ffmpeg/ffmpeg.dart" as ffmpeg;
import "package:flutter/services.dart";
import "package:logging/logging.dart";
import "package:path/path.dart" as p;
import "package:path_provider/path_provider.dart";
import "package:photos/core/event_bus.dart";
import "package:photos/db/files_db.dart";
import "package:photos/events/local_photos_updated_event.dart";
import "package:photos/models/file/file.dart";
import "package:photos/services/ffmpeg_service.dart";
import "package:photos/services/format_convert/format_converter.dart";
import "package:photos/services/format_convert/in_place_replacer.dart";
import "package:photos/services/format_convert/picture_check.dart";
import "package:photos/services/sync/local_sync_service.dart";
import "package:photos/src/rust/api/image_processing_api.dart";

class FormatConvertService {
  FormatConvertService._();

  static final instance = FormatConvertService._();

  static const _channel = MethodChannel("io.ente.photos/media_file_access");
  static const _scanChunk = 40;

  final _logger = Logger("FormatConvertService");

  /// The capture time of each file of the last scan.
  final _captureTimes = <String, DateTime>{};
  Future<void>? _recovery;

  /// Not the cache folder: the safety copy must survive.
  Future<Directory> _workFolder() async => Directory(
    p.join((await getApplicationSupportDirectory()).path, "format_convert"),
  );

  /// Puts the original back if the app stopped while it replaced a file.
  /// Never throws. After a failure the next call tries again.
  Future<void> recover() => _recovery ??= _recover().whenComplete(() {
    _recovery = null;
  });

  Future<void> _recover() async {
    try {
      final folder = await _workFolder();
      if (!await folder.exists()) return;
      final restored = await Isolate.run(
        () => InPlaceReplacer(folder).recoverSync(),
      );
      if (restored != null) {
        await _scanFile(restored);
        _logger.warning("Put one original back after an interrupted run");
      }
    } catch (e, s) {
      _logger.severe("Could not put an original back", e, s);
    }
  }

  /// Every image and video that is not a JPG or an MP4.
  Future<List<ConvertItem>> scan({
    void Function(int done, int total)? onProgress,
  }) async {
    await recover();
    final list = await _channel.invokeListMethod<Map>("list") ?? const [];
    _captureTimes.clear();
    final sources = <ConvertSource>[];
    for (final entry in list) {
      final id = entry["id"] as String;
      _captureTimes[id] = DateTime.fromMillisecondsSinceEpoch(
        entry["timeMs"] as int,
      );
      sources.add(
        ConvertSource(
          id: id,
          path: entry["path"] as String,
          isVideo: entry["video"] as bool,
        ),
      );
    }
    final items = <ConvertItem>[];
    for (var i = 0; i < sources.length; i += _scanChunk) {
      final end = min(i + _scanChunk, sources.length);
      final chunk = sources.sublist(i, end);
      items.addAll(await Isolate.run(() => scanSourcesSync(chunk)));
      onProgress?.call(end, sources.length);
    }
    // The place in the timeline comes from the gallery, when it has the file.
    for (final file in await _galleryFiles(items.map((i) => i.source.id))) {
      final time = file.creationTime ?? 0;
      if (time > 0) {
        _captureTimes[file.localID!] = DateTime.fromMicrosecondsSinceEpoch(
          time,
        );
      }
    }
    _logger.info("Format scan: ${items.length} of ${sources.length} files");
    return items;
  }

  /// Converts [items] one after the other. A cancel takes effect after the
  /// current file.
  Future<List<ConvertResult>> run(
    List<ConvertItem> items, {
    required bool dropExtraData,
    required bool Function() isCancelled,
    required void Function(int done, ConvertItem current) onProgress,
  }) async {
    final converter = FormatConverter(
      tools: _DeviceTools(),
      workFolder: await _workFolder(),
    );
    final results = <ConvertResult>[];
    final changedFiles = <EnteFile>[];
    var hasNewID = false;
    for (final item in items) {
      if (isCancelled()) break;
      onProgress(results.length, item);
      final watch = Stopwatch()..start();
      final result = await converter.convert(
        item,
        captureTime: _captureTimes[item.source.id] ?? DateTime.now(),
        dropExtraData: dropExtraData,
      );
      results.add(result);
      _log(result, watch.elapsedMilliseconds);
      if (!result.isChanged) continue;
      try {
        final newID = await _scanFile(result.path);
        if (newID == item.source.id) {
          changedFiles.addAll(await _updateGallery(result));
        } else {
          hasNewID = true;
          _logger.warning("The media ID changed: ${item.source.id} -> $newID");
        }
      } catch (e, s) {
        // The file itself is complete. The next sync corrects the gallery.
        hasNewID = true;
        _logger.warning("Could not update the gallery for a file", e, s);
      }
    }
    if (changedFiles.isNotEmpty) {
      Bus.instance.fire(
        LocalPhotosUpdatedEvent(changedFiles, source: "formatConvert"),
      );
    }
    try {
      if (hasNewID) {
        await LocalSyncService.instance.syncAll();
      } else if (changedFiles.isNotEmpty) {
        await LocalSyncService.instance.checkAndSync();
      }
    } catch (e, s) {
      _logger.warning("Local sync after the conversion failed", e, s);
    }
    return results;
  }

  /// No file name in the log: the owner exports it.
  void _log(ConvertResult result, int milliseconds) {
    final item = result.item;
    _logger.info(
      "Convert ${item.source.id} ${item.format}: ${result.status.name}"
      "${result.skip == null ? "" : " (${result.skip!.name})"}, "
      "${item.sizeBytes} -> ${result.outputBytes} bytes"
      "${result.quality == null ? "" : ", quality ${result.quality}, "
                "${result.psnr!.toStringAsFixed(1)} dB"}"
      ", $milliseconds ms",
    );
  }

  Future<String?> _scanFile(String path) =>
      _channel.invokeMethod<String>("scan", {"path": path});

  Future<List<EnteFile>> _galleryFiles(Iterable<String> ids) async {
    final all = ids.toList();
    final files = <EnteFile>[];
    for (var i = 0; i < all.length; i += 500) {
      files.addAll(
        await FilesDB.instance.getLocalFiles(
          all.sublist(i, min(i + 500, all.length)),
        ),
      );
    }
    return files;
  }

  /// The sync does not change the name of a file that the gallery knows.
  Future<List<EnteFile>> _updateGallery(ConvertResult result) async {
    final files = await _galleryFiles([result.item.source.id]);
    for (final file in files) {
      file.title = p.basename(result.path);
      file.fileSize = result.outputBytes;
      await FilesDB.instance.update(file);
    }
    return files;
  }
}

class _DeviceTools implements ConvertTools {
  @override
  Future<EncodedJpeg?> encodeJpeg(
    String path, {
    required bool isDisplayP3,
  }) async {
    final jpeg = await convertFileToJpeg(
      imagePath: path,
      isDisplayP3: isDisplayP3,
      qualities: kConvertQualities,
      minPsnr: kConvertMinPsnr,
    );
    if (jpeg == null) return null;
    return EncodedJpeg(
      bytes: jpeg.jpeg,
      quality: jpeg.quality,
      psnr: jpeg.psnr,
    );
  }

  @override
  Future<CheckPicture> decodeForCheck(String path) async {
    final reply = await FormatConvertService._channel
        .invokeMapMethod<String, dynamic>("decode", {
          "path": path,
          "side": kCheckSide,
        });
    return CheckPicture(
      width: reply!["width"] as int,
      height: reply["height"] as int,
      rgba: reply["rgba"] as Uint8List,
    );
  }

  @override
  Future<Map<String, dynamic>> probe(String path) => ffmpeg.probeMedia(path);

  @override
  Future<void> runFfmpeg(List<String> arguments) async {
    final result = await FfmpegService.instance.start(arguments).completed;
    if (result.isSuccess) return;
    final lines = result.output.trim().split("\n");
    throw FormatException("FFmpeg failed: ${lines.last}");
  }

  @override
  Future<int> freeBytes(String path) async =>
      await FormatConvertService._channel.invokeMethod<int>("freeBytes", {
        "folder": p.dirname(path),
      }) ??
      0;
}
