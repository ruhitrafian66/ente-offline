// Offline fork: rules for the video part of the "Convert to JPG and MP4" tool.
//
// The video is never encoded again. FFmpeg copies the encoded pictures and
// the encoded sound from the old container into an MP4, so the quality is
// exactly the same. A video whose codec cannot be in an MP4 stays as it is.
//
// This file must stay free of Flutter, plugin and app imports so that the unit
// tests can run it in isolation.

import "dart:convert";
import "dart:io";
import "dart:typed_data";

import "package:photos/services/format_convert/image_facts.dart"
    show ConvertSkip;

/// The container of a video, from the first bytes of the file: "MP4", "MOV",
/// "3GP", "MKV" (also WebM), "AVI", "FLV", "WMV", "MPEG-TS", "MPEG-PS", or
/// null. [bytes] needs at least 400 bytes for the MPEG-TS check.
String? sniffVideoContainer(Uint8List bytes) {
  bool at(int offset, List<int> values) {
    if (offset + values.length > bytes.length) return false;
    for (var i = 0; i < values.length; i++) {
      if (bytes[offset + i] != values[i]) return false;
    }
    return true;
  }

  if (at(4, "ftyp".codeUnits)) {
    if (at(8, "qt  ".codeUnits)) return "MOV";
    if (at(8, "3g".codeUnits)) return "3GP";
    return "MP4";
  }
  for (final type in const ["moov", "mdat", "wide", "free", "skip"]) {
    if (at(4, type.codeUnits)) return "MOV";
  }
  if (at(0, const [0x1A, 0x45, 0xDF, 0xA3])) return "MKV";
  if (at(0, "RIFF".codeUnits) && at(8, "AVI ".codeUnits)) return "AVI";
  if (at(0, "FLV".codeUnits)) return "FLV";
  if (at(0, const [0x30, 0x26, 0xB2, 0x75])) return "WMV";
  if (at(0, const [0x00, 0x00, 0x01, 0xBA])) return "MPEG-PS";
  if (at(0, const [0x47]) && at(188, const [0x47]) && at(376, const [0x47])) {
    return "MPEG-TS";
  }
  if (at(4, const [0x47]) && at(196, const [0x47]) && at(388, const [0x47])) {
    return "MPEG-TS";
  }
  return null;
}

const _videoCodecs = {"h264", "hevc", "mpeg4", "av1", "vp9"};
const _audioCodecs = {"aac", "mp3", "ac3", "eac3", "opus", "flac", "alac"};

/// Data tracks with no use outside the camera or the editor that wrote them:
/// a time code, and the frame data of an iPhone.
const _droppedDataTags = {"tmcd", "mebx"};

class VideoRemuxPlan {
  final ConvertSkip? skip;

  /// Stream numbers of the source that go into the MP4.
  final List<int> streams;
  final bool isHevc;

  /// Uncompressed sound becomes FLAC, which is lossless. Android players do
  /// not read uncompressed sound in an MP4.
  final bool soundToFlac;

  /// ISO 6709, for example "+12.3400+056.7800/".
  final String? location;
  final bool hasCreationTime;

  const VideoRemuxPlan({
    this.skip,
    this.streams = const [],
    this.isHevc = false,
    this.soundToFlac = false,
    this.location,
    this.hasCreationTime = false,
  });
}

List<Map<String, dynamic>> _streamsOf(Map<String, dynamic> probe) => [
  for (final stream in probe["streams"] as List? ?? const [])
    (stream as Map).cast<String, dynamic>(),
];

/// [probe] is the ffprobe JSON (streams and format).
VideoRemuxPlan planVideoRemux(Map<String, dynamic> probe) {
  final streams = <int>[];
  var videos = 0;
  var isHevc = false;
  var pcmTracks = 0;
  var audioTracks = 0;
  for (final stream in _streamsOf(probe)) {
    final codec = stream["codec_name"] as String? ?? "";
    final index = stream["index"] as int;
    switch (stream["codec_type"]) {
      case "video":
        final disposition = stream["disposition"] as Map? ?? const {};
        if (disposition["attached_pic"] == 1) {
          return const VideoRemuxPlan(skip: ConvertSkip.videoTracks);
        }
        if (!_videoCodecs.contains(codec)) {
          return const VideoRemuxPlan(skip: ConvertSkip.videoCodec);
        }
        videos++;
        isHevc = isHevc || codec == "hevc";
        streams.add(index);
      case "audio":
        audioTracks++;
        if (codec.startsWith("pcm_") && _isLosslessInFlac(codec)) {
          pcmTracks++;
        } else if (!_audioCodecs.contains(codec)) {
          return const VideoRemuxPlan(skip: ConvertSkip.videoCodec);
        }
        streams.add(index);
      case "data" when _droppedDataTags.contains(stream["codec_tag_string"]):
        break;
      default:
        return const VideoRemuxPlan(skip: ConvertSkip.videoTracks);
    }
  }
  if (videos == 0) return const VideoRemuxPlan(skip: ConvertSkip.unreadable);
  if (pcmTracks > 0 && pcmTracks != audioTracks) {
    return const VideoRemuxPlan(skip: ConvertSkip.videoTracks);
  }
  final tags = ((probe["format"] as Map?)?["tags"] as Map? ?? const {}).map(
    (key, value) => MapEntry("$key".toLowerCase(), "$value"),
  );
  return VideoRemuxPlan(
    streams: streams,
    isHevc: isHevc,
    soundToFlac: pcmTracks > 0,
    location: tags["com.apple.quicktime.location.iso6709"] ?? tags["location"],
    hasCreationTime: tags.containsKey("creation_time"),
  );
}

/// FLAC holds integer samples of up to 24 bits here.
bool _isLosslessInFlac(String codec) =>
    RegExp(r"^pcm_[su](8|16|24)(le|be)?$").hasMatch(codec);

List<String> remuxArguments(
  VideoRemuxPlan plan, {
  required String input,
  required String output,
  required DateTime captureTime,
}) => [
  "-y",
  "-i",
  input,
  for (final stream in plan.streams) ...["-map", "0:$stream"],
  "-c",
  "copy",
  if (plan.soundToFlac) ...["-c:a", "flac"],
  // Permits FLAC, and keeps the Dolby Vision data of a video.
  "-strict",
  "-2",
  // The tag that Apple devices need. The data is the same.
  if (plan.isHevc) ...["-tag:v", "hvc1"],
  "-map_metadata",
  "0",
  if (!plan.hasCreationTime) ...[
    "-metadata",
    "creation_time=${captureTime.toUtc().toIso8601String()}",
  ],
  "-movflags",
  "use_metadata_tags",
  "-f",
  "mp4",
  output,
];

/// Arguments that write one checksum for each stream to [output].
///
/// With [decode] false the encoded pictures are compared, which is fast. Some
/// containers (MPEG-TS, AVI) store the same pictures with other separators.
/// Then [decode] true compares the decoded pictures and the decoded sound.
List<String> streamHashArguments(
  List<int> streams, {
  required String input,
  required String output,
  required bool decode,
  required bool decodeSound,
}) => [
  "-y",
  "-i",
  input,
  for (final stream in streams) ...["-map", "0:$stream"],
  if (decode) ...["-fps_mode", "passthrough"] else ...["-c", "copy"],
  if (decode || decodeSound) ...["-c:a", "pcm_s32le"],
  "-f",
  "streamhash",
  "-hash",
  "md5",
  output,
];

/// The "stream, size, hash" lines, without the header lines, which name the
/// time base of the container.
List<String> streamHashes(String text) => [
  for (final line in const LineSplitter().convert(text))
    if (line.trim().isNotEmpty && !line.startsWith("#"))
      line.replaceAll(RegExp(r"\s"), ""),
];

/// Null when the MP4 shows the video in the same way as the source.
String? compareRemux(
  Map<String, dynamic> source,
  VideoRemuxPlan plan,
  Map<String, dynamic> output,
) {
  final before = [
    for (final stream in _streamsOf(source))
      if (plan.streams.contains(stream["index"])) stream,
  ];
  final after = _streamsOf(output);
  if (before.length != after.length) return "The MP4 has other tracks";
  for (var i = 0; i < before.length; i++) {
    for (final key in const ["codec_type", "width", "height"]) {
      if (before[i][key] != after[i][key]) return "The MP4 has another $key";
    }
    if (_rotationOf(before[i]) != _rotationOf(after[i])) {
      return "The MP4 has another rotation";
    }
  }
  double? duration(Map<String, dynamic> probe) =>
      double.tryParse("${(probe["format"] as Map?)?["duration"]}");
  final a = duration(source);
  final b = duration(output);
  if (a != null && b != null && (a - b).abs() > 0.5) {
    return "The MP4 has another duration ($b s, source $a s)";
  }
  return null;
}

int _rotationOf(Map<String, dynamic> stream) {
  for (final data in stream["side_data_list"] as List? ?? const []) {
    final rotation = (data as Map)["rotation"];
    if (rotation is num) return rotation.round() % 360;
  }
  return 0;
}

// ---------------------------------------------------------------------------
// GPS position
// ---------------------------------------------------------------------------

/// Adds the "©xyz" box with [location] to the MP4 at [path]. Android reads the
/// position of a video only from that box, and FFmpeg does not write it.
///
/// The "moov" box must be the last box, as FFmpeg writes it, so that no offset
/// in the file changes. Returns false when the file has another structure.
bool addMp4LocationSync(String path, String location) {
  final file = File(path).openSync(mode: FileMode.append);
  try {
    final length = file.lengthSync();
    var offset = 0;
    var moovSize = 0;
    while (offset + 8 <= length) {
      file.setPositionSync(offset);
      final header = ByteData.sublistView(file.readSync(16));
      var size = header.getUint32(0);
      final type = String.fromCharCodes([
        for (var i = 4; i < 8; i++) header.getUint8(i),
      ]);
      if (size == 1) size = header.getUint64(8);
      if (size < 8) return false;
      if (type == "moov") {
        if (offset + size != length) return false;
        moovSize = size;
        break;
      }
      offset += size;
    }
    if (moovSize == 0) return false;
    file.setPositionSync(offset);
    final moov = file.readSync(moovSize);
    final changed = _moovWithLocation(moov, location);
    file.setPositionSync(offset);
    file.writeFromSync(changed);
    file.flushSync();
    return true;
  } finally {
    file.closeSync();
  }
}

Uint8List _moovWithLocation(Uint8List moov, String location) {
  final text = ascii.encode(location);
  // Text length, language (15 bits, "eng"), text.
  final box = _box(
    const [0xA9, 0x78, 0x79, 0x7A],
    [text.length >> 8, text.length & 0xFF, 0x15, 0xC7, ...text],
  );
  final data = ByteData.sublistView(moov);
  final children = <int>[];
  var isAdded = false;
  var offset = 8;
  while (offset + 8 <= moov.length) {
    final size = data.getUint32(offset);
    if (size < 8 || offset + size > moov.length) {
      throw const FormatException("Unknown structure in the MP4");
    }
    final child = Uint8List.sublistView(moov, offset, offset + size);
    if (String.fromCharCodes(child, 4, 8) == "udta") {
      children.addAll(_box("udta".codeUnits, [...child.sublist(8), ...box]));
      isAdded = true;
    } else {
      children.addAll(child);
    }
    offset += size;
  }
  if (!isAdded) children.addAll(_box("udta".codeUnits, box));
  return _box("moov".codeUnits, children);
}

Uint8List _box(List<int> type, List<int> content) {
  final out = Uint8List(8 + content.length);
  ByteData.sublistView(out).setUint32(0, out.length);
  out.setRange(4, 8, type);
  out.setRange(8, out.length, content);
  return out;
}
