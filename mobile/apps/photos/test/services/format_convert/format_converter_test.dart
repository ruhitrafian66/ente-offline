import "dart:convert";
import "dart:io";
import "dart:typed_data";

import "package:flutter_test/flutter_test.dart";
import "package:image/image.dart" as img;
import "package:path/path.dart" as p;
import "package:photos/services/format_convert/format_converter.dart";
import "package:photos/services/format_convert/image_facts.dart";
import "package:photos/services/format_convert/picture_check.dart";
import "package:photos/services/format_convert/video_remux.dart";

import "heif_test_file.dart";

final _time = DateTime.utc(2024, 3, 9, 12, 5, 42);

/// FFmpeg of the computer, and a JPEG encoder in Dart.
class _Tools implements ConvertTools {
  bool isTransparent = false;
  int sourceWidth = 20;
  int free = 1 << 40;

  /// Changes the output of the remux step, to simulate a bad copy.
  void Function(String output)? damage;

  @override
  Future<EncodedJpeg?> encodeJpeg(
    String path, {
    required bool isDisplayP3,
  }) async {
    if (isTransparent) return null;
    return EncodedJpeg(
      bytes: img.encodeJpg(img.Image(width: 20, height: 10)),
      quality: 95,
      psnr: 50,
    );
  }

  @override
  Future<CheckPicture> decodeForCheck(String path) async => CheckPicture(
    width: path.endsWith(".tmp") ? 20 : sourceWidth,
    height: 10,
    rgba: Uint8List(kCheckSide * kCheckSide * 4),
  );

  @override
  Future<Map<String, dynamic>> probe(String path) async {
    final result = await Process.run("ffprobe", [
      "-v", "error", "-show_streams", "-show_format", "-of", "json", path, //
    ]);
    return jsonDecode(result.stdout as String) as Map<String, dynamic>;
  }

  @override
  Future<void> runFfmpeg(List<String> arguments) async {
    final result = await Process.run("ffmpeg", ["-v", "error", ...arguments]);
    if (result.exitCode != 0) throw StateError("${result.stderr}");
    if (arguments.contains("use_metadata_tags")) damage?.call(arguments.last);
  }

  @override
  Future<int> freeBytes(String path) async => free;
}

bool _hasFfmpeg() {
  try {
    return Process.runSync("ffmpeg", ["-version"]).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

void main() {
  late Directory root;
  late _Tools tools;
  late FormatConverter converter;

  setUp(() {
    root = Directory.systemTemp.createTempSync("converter_test");
    tools = _Tools();
    converter = FormatConverter(
      tools: tools,
      workFolder: Directory(p.join(root.path, "work")),
    );
  });

  tearDown(() => root.deleteSync(recursive: true));

  String write(String name, List<int> bytes) {
    final path = p.join(root.path, name);
    File(path).writeAsBytesSync(bytes);
    return path;
  }

  ConvertItem? scan(String path, {bool isVideo = false}) => scanSourcesSync([
    ConvertSource(id: "1", path: path, isVideo: isVideo),
  ]).firstOrNull;

  Future<ConvertResult> convert(ConvertItem item, {bool drop = false}) =>
      converter.convert(item, captureTime: _time, dropExtraData: drop);

  group("scan", () {
    test("leaves JPG and MP4 files out", () {
      final jpg = img.encodeJpg(img.Image(width: 4, height: 4));
      expect(scan(write("a.jpg", jpg)), isNull);
      expect(scan(write("a.JPEG", jpg)), isNull);
      final mp4 = "\x00\x00\x00\x18ftypisom".codeUnits;
      expect(scan(write("a.mp4", mp4), isVideo: true), isNull);
      expect(scan(write("a.m4v", mp4), isVideo: true)!.isRenameOnly, isTrue);
    });

    test("uses the data, not the name", () {
      final png = img.encodePng(img.Image(width: 4, height: 4));
      expect(scan(write("a.jpg", png))!.format, "PNG");
    });

    test("a missing file does not stop the scan", () {
      expect(scan("${root.path}/x.png")!.skip, ConvertSkip.unreadable);
    });

    test("leaves the files of other apps alone", () {
      expect(
        isOtherAppPath("/storage/emulated/0/Android/media/x/a.webp"),
        isTrue,
      );
      expect(isOtherAppPath("/storage/1234-ABCD/Android/media/a.webp"), isTrue);
      expect(
        isOtherAppPath("/storage/emulated/0/DCIM/Android/a.webp"),
        isFalse,
      );
    });

    test("names the containers", () {
      String? sniff(List<int> bytes) =>
          sniffVideoContainer(Uint8List.fromList(bytes));
      expect(sniff("\x00\x00\x00\x14ftypqt  ".codeUnits), "MOV");
      expect(sniff("\x00\x00\x00\x14ftyp3gp5".codeUnits), "3GP");
      expect(sniff("\x00\x00\x00\x08wide".codeUnits), "MOV");
      expect(sniff("RIFF\x00\x00\x00\x00AVI ".codeUnits), "AVI");
      expect(sniff([1, 2, 3]), isNull);
    });
  });

  group("images", () {
    test("a HEIF file becomes a JPG in place", () async {
      final path = write("a.heic", buildHeif());
      final modified = DateTime(2023, 5, 6, 7, 8, 9);
      File(path).setLastModifiedSync(modified);
      final result = await convert(scan(path)!);

      expect(result.message, isNull);
      expect(result.status, ConvertStatus.converted);
      expect(result.path, p.join(root.path, "a.jpg"));
      expect(File(path).existsSync(), isFalse);
      expect(File(result.path).lastModifiedSync(), modified);
      expect(img.decodeJpg(File(result.path).readAsBytesSync())!.width, 20);
      expect(converter.workFolder.listSync(), isEmpty);
    });

    test("a JPG with a wrong name is renamed, its data stays", () async {
      final jpg = img.encodeJpg(img.Image(width: 4, height: 4));
      final result = await convert(scan(write("a.png", jpg))!);
      expect(result.status, ConvertStatus.renamed);
      expect(File(result.path).readAsBytesSync(), jpg);
      expect(p.basename(result.path), "a.jpg");
    });

    test("does not write over a JPG with the same name", () async {
      write("a.jpg", [7]);
      final result = await convert(scan(write("a.heic", buildHeif()))!);
      expect(p.basename(result.path), "a (1).jpg");
      expect(File(p.join(root.path, "a.jpg")).readAsBytesSync(), [7]);
    });

    test("extra data is dropped only when the user permits it", () async {
      final path = write("a.heic", buildHeif(auxiliaryType: "urn:x"));
      final item = scan(path)!;
      final kept = await convert(item);
      expect(kept.skip, ConvertSkip.extraData);
      expect(File(path).existsSync(), isTrue);
      expect((await convert(item, drop: true)).status, ConvertStatus.converted);
    });

    test("keeps the original when a check fails", () async {
      final bytes = buildHeif();
      final path = write("a.heic", bytes);
      final item = scan(path)!;

      tools.isTransparent = true;
      expect((await convert(item)).skip, ConvertSkip.transparent);
      tools.isTransparent = false;
      tools.sourceWidth = 10;
      expect((await convert(item)).message, contains("another size"));
      tools.sourceWidth = 20;
      tools.free = 1000;
      expect((await convert(item)).status, ConvertStatus.failed);

      expect(File(path).readAsBytesSync(), bytes);
      expect(root.listSync().whereType<File>(), hasLength(1));
      expect(converter.workFolder.listSync(), isEmpty);
    });
  });

  group("videos", skip: _hasFfmpeg() ? false : "FFmpeg is not installed", () {
    Future<String> make(String name, List<String> options) async {
      final path = p.join(root.path, name);
      final result = await Process.run("ffmpeg", [
        "-v", "error", //
        "-f", "lavfi", "-i", "testsrc2=s=160x120:r=30:d=1", //
        "-f", "lavfi", "-i", "sine=d=1", //
        "-pix_fmt", "yuv420p", ...options, path,
      ]);
      expect(result.stderr, "");
      return path;
    }

    const h264 = ["-c:v", "libx264", "-preset", "ultrafast"];

    test("a MOV keeps its date and its position", () async {
      final path = await make("a.mov", [
        ...h264, "-c:a", "aac", //
        "-metadata", "creation_time=2020-01-02T03:04:05Z", //
        "-metadata", "location=+12.3400+056.7800/",
      ]);
      final result = await convert(scan(path, isVideo: true)!);
      expect(result.message, isNull);
      expect(result.status, ConvertStatus.converted);
      expect(p.basename(result.path), "a.mp4");
      expect(File(path).existsSync(), isFalse);

      final bytes = File(result.path).readAsBytesSync();
      expect(sniffVideoContainer(bytes), "MP4");
      expect(
        latin1.decode(bytes),
        contains("\u00A9xyz\x00\x12\x15\xC7+12.3400+056.7800/"),
      );
      final stream = (await tools.probe(result.path))["streams"][0] as Map;
      expect(
        (stream["tags"] as Map)["creation_time"],
        startsWith("2020-01-02T03:04:05"),
      );
    });

    test("other containers, and uncompressed sound", () async {
      final paths = [
        await make("b.mkv", [...h264, "-c:a", "aac"]),
        await make("c.ts", [...h264, "-c:a", "aac"]),
        await make("d.avi", [...h264, "-c:a", "libmp3lame"]),
        await make("e.mov", [...h264, "-c:a", "pcm_s16le"]),
        await make("f.mov", [...h264, "-c:a", "pcm_s24le"]),
      ];
      for (final path in paths) {
        final result = await convert(scan(path, isVideo: true)!);
        expect(result.message, isNull, reason: path);
        expect(result.status, ConvertStatus.converted, reason: path);
        final probe = await tools.probe(result.path);
        // A source with no date gets the time of the gallery.
        expect(
          (probe["streams"][0]["tags"] as Map)["creation_time"],
          startsWith("2024-03-09T12:05:42"),
          reason: path,
        );
      }
    });

    test("a codec that an MP4 cannot hold is not touched", () async {
      final path = await make("a.avi", ["-c:v", "mjpeg", "-c:a", "aac"]);
      final before = File(path).readAsBytesSync();
      final result = await convert(scan(path, isVideo: true)!);
      expect(result.skip, ConvertSkip.videoCodec);
      expect(File(path).readAsBytesSync(), before);
    });

    test("a changed picture in the MP4 keeps the original", () async {
      final path = await make("a.mov", [...h264, "-c:a", "aac"]);
      final before = File(path).readAsBytesSync();
      tools.damage = (output) {
        final file = File(output).openSync(mode: FileMode.append);
        file.setPositionSync(3000);
        file.writeFromSync(List.filled(200, 0x55));
        file.closeSync();
      };
      final result = await convert(scan(path, isVideo: true)!);
      expect(result.status, ConvertStatus.failed);
      expect(File(path).readAsBytesSync(), before);
    });
  });

  test("a track that an MP4 cannot keep stops the plan", () {
    Map<String, dynamic> stream(int index, String type, String codec) => {
      "index": index,
      "codec_type": type,
      "codec_name": codec,
      "codec_tag_string": codec,
    };
    VideoRemuxPlan plan(List<Map<String, dynamic>> streams) =>
        planVideoRemux({"streams": streams});
    final video = stream(0, "video", "h264");
    expect(plan([video, stream(1, "data", "tmcd")]).streams, [0]);
    expect(
      plan([video, stream(1, "data", "gpmd")]).skip,
      ConvertSkip.videoTracks,
    );
    expect(
      plan([video, stream(1, "subtitle", "ass")]).skip,
      ConvertSkip.videoTracks,
    );
    expect(
      plan([video, stream(1, "audio", "amr_nb")]).skip,
      ConvertSkip.videoCodec,
    );
    expect(
      plan([video, stream(1, "audio", "pcm_f32le")]).skip,
      ConvertSkip.videoCodec,
    );
    expect(plan([stream(0, "audio", "aac")]).skip, ConvertSkip.unreadable);
  });
}
