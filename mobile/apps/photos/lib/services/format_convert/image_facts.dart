// Offline fork: what the "Convert to JPG and MP4" tool must know about an
// image file before it replaces the file with a JPG: the real format, the
// metadata, and what a JPG cannot keep.
//
// This file must stay free of Flutter, plugin and app imports so that the unit
// tests can run it in isolation.

import "dart:convert";
import "dart:io" show ZLibDecoder;
import "dart:typed_data";

import "package:image/image.dart" as img;
import "package:path/path.dart" as p;
import "package:photos/services/format_convert/heif_info.dart";
import "package:photos/services/image_compress_core.dart"
    show exifSegmentUpright, sniffImageFormat;
import "package:photos/services/png_to_jpg_core.dart"
    show exifDateTimeString, exifOffsetString;

/// Why a file stays as it is.
enum ConvertSkip {
  unknownFormat("The format is not known"),
  unreadable("The file cannot be read"),
  animated("Animation: a JPG has one picture only"),
  transparent("Has transparent areas"),
  rawPhoto("RAW photo: a JPG would lose data"),
  severalPictures("Has several pictures"),
  highBitDepth("HDR or more than 8 bits for each colour"),
  extraData("Has HDR, depth or motion data"),
  metadataTooLarge("The metadata does not fit in a JPG"),
  colourSpace("The colour space is not supported"),
  videoCodec("The codec cannot be in an MP4 without a new encode"),
  videoTracks("Has tracks that an MP4 cannot keep"),
  otherApp("In a folder of another app, which needs the old name");

  final String label;

  const ConvertSkip(this.label);
}

class ImageFacts {
  /// For example "HEIF" or "PNG". From the data, never from the name.
  final String format;
  final ConvertSkip? skip;

  /// The main picture can become a JPG, but the file also has HDR, depth or
  /// motion data, which would be lost.
  final bool hasExtraData;

  /// "Exif\0\0" and the TIFF block.
  final Uint8List? exif;
  final Uint8List? xmp;

  /// Text entries of a PNG or a GIF.
  final List<String> comments;

  /// The colours are Display P3 and the file has no ICC profile.
  final bool isDisplayP3;

  const ImageFacts({
    required this.format,
    this.skip,
    this.hasExtraData = false,
    this.exif,
    this.xmp,
    this.comments = const [],
    this.isDisplayP3 = false,
  });
}

/// More data than this outside the picture is a video or a second picture.
const _maxUnknownBytes = 64 * 1024;

const _rawExtensions = {
  ".dng", ".cr2", ".cr3", ".nef", ".arw", ".orf", ".rw2", ".raf", ".pef", //
  ".srw",
};

const _exifPrefix = [0x45, 0x78, 0x69, 0x66, 0, 0]; // "Exif\0\0"

/// [bytes] is the complete file.
ImageFacts inspectImage(Uint8List bytes, {required String path}) {
  if (_rawExtensions.contains(p.extension(path).toLowerCase())) {
    return const ImageFacts(format: "RAW", skip: ConvertSkip.rawPhoto);
  }
  final format = sniffImageFormat(bytes);
  try {
    switch (format) {
      case "JPG":
      case "BMP":
        return ImageFacts(format: format!);
      case "PNG":
        return _inspectPng(bytes);
      case "WebP":
        return _inspectWebp(bytes);
      case "GIF":
        return _inspectGif(bytes);
      case "TIFF":
        return _inspectTiff(bytes);
      default:
        final heif = heifFormatOf(bytes);
        if (heif != null) return _inspectHeif(bytes, heif);
        return const ImageFacts(
          format: "unknown",
          skip: ConvertSkip.unknownFormat,
        );
    }
  } catch (_) {
    // A broken structure: the tool must not touch the file.
    return ImageFacts(
      format: format ?? "unknown",
      skip: ConvertSkip.unreadable,
    );
  }
}

ImageFacts _inspectHeif(Uint8List bytes, String format) {
  final info = parseHeif(bytes);
  if (info == null) {
    return ImageFacts(format: format, skip: ConvertSkip.unreadable);
  }
  ConvertSkip? skip;
  if (info.isSequence) {
    skip = ConvertSkip.animated;
  } else if (info.hasExtraImages) {
    skip = ConvertSkip.severalPictures;
  } else if (info.isHighBitDepth) {
    skip = ConvertSkip.highBitDepth;
  } else if (!const {null, 1, 5, 6, 12}.contains(info.colourPrimaries)) {
    // 1, 5 and 6 are shown as sRGB; 12 is Display P3.
    skip = ConvertSkip.colourSpace;
  }
  return ImageFacts(
    format: format,
    skip: skip,
    hasExtraData: info.hasAuxiliaryImages || info.extraBytes > _maxUnknownBytes,
    exif: info.exif,
    xmp: info.xmp,
    isDisplayP3: info.colourPrimaries == 12,
  );
}

ImageFacts _inspectPng(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  final comments = <String>[];
  Uint8List? exif;
  Uint8List? xmp;
  var isAnimated = false;
  var isHighBitDepth = false;
  int? primaries;
  int? transfer;
  var hasEnd = false;
  var offset = 8;
  while (offset + 12 <= bytes.length && !hasEnd) {
    final length = data.getUint32(offset);
    final type = String.fromCharCodes(bytes, offset + 4, offset + 8);
    final end = offset + 8 + length;
    if (end + 4 > bytes.length) throw const FormatException("Cut PNG");
    final content = Uint8List.sublistView(bytes, offset + 8, end);
    switch (type) {
      case "IHDR":
        isHighBitDepth = content[8] > 8;
      case "cICP":
        primaries = content[0];
        transfer = content[1];
      case "acTL":
        isAnimated = true;
      case "eXIf":
        exif = _withExifPrefix(content);
      case "tEXt":
        final zero = content.indexOf(0);
        final key = latin1.decode(content.sublist(0, zero));
        comments.add("$key: ${latin1.decode(content.sublist(zero + 1))}");
      case "zTXt":
        final zero = content.indexOf(0);
        final key = latin1.decode(content.sublist(0, zero));
        comments.add("$key: ${latin1.decode(_inflate(content, zero + 2))}");
      case "iTXt":
        final zero = content.indexOf(0);
        final key = latin1.decode(content.sublist(0, zero));
        final isCompressed = content[zero + 1] == 1;
        // The language tag and the translated key end with a zero.
        final language = content.indexOf(0, zero + 3);
        final start = content.indexOf(0, language + 1) + 1;
        final text = isCompressed
            ? _inflate(content, start)
            : content.sublist(start);
        if (key == "XML:com.adobe.xmp") {
          xmp = text;
        } else {
          comments.add("$key: ${utf8.decode(text, allowMalformed: true)}");
        }
      case "IEND":
        hasEnd = true;
    }
    offset = end + 4;
  }
  if (!hasEnd) throw const FormatException("Cut PNG");
  ConvertSkip? skip;
  if (isAnimated) {
    skip = ConvertSkip.animated;
  } else if (isHighBitDepth || transfer == 16 || transfer == 18) {
    // 16 and 18 are the HDR curves PQ and HLG.
    skip = ConvertSkip.highBitDepth;
  } else if (!const {null, 1, 12}.contains(primaries)) {
    skip = ConvertSkip.colourSpace;
  }
  return ImageFacts(
    format: "PNG",
    skip: skip,
    isDisplayP3: primaries == 12,
    hasExtraData: bytes.length - offset > _maxUnknownBytes,
    exif: exif,
    xmp: xmp,
    comments: comments,
  );
}

Uint8List _inflate(Uint8List content, int start) =>
    Uint8List.fromList(ZLibDecoder().convert(content.sublist(start)));

ImageFacts _inspectWebp(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  Uint8List? exif;
  Uint8List? xmp;
  var isAnimated = false;
  final fileEnd = 8 + data.getUint32(4, Endian.little);
  if (fileEnd > bytes.length) throw const FormatException("Cut WebP");
  var offset = 12;
  while (offset + 8 <= fileEnd) {
    final type = String.fromCharCodes(bytes, offset, offset + 4);
    final length = data.getUint32(offset + 4, Endian.little);
    final end = offset + 8 + length;
    if (end > bytes.length) throw const FormatException("Cut WebP");
    final content = Uint8List.sublistView(bytes, offset + 8, end);
    switch (type) {
      case "ANIM":
      case "ANMF":
        isAnimated = true;
      case "EXIF":
        exif = _withExifPrefix(content);
      case "XMP ":
        xmp = Uint8List.fromList(content);
    }
    offset = end + (length & 1);
  }
  return ImageFacts(
    format: "WebP",
    skip: isAnimated ? ConvertSkip.animated : null,
    hasExtraData: bytes.length - fileEnd > _maxUnknownBytes,
    exif: exif,
    xmp: xmp,
  );
}

ImageFacts _inspectGif(Uint8List bytes) {
  int tableBytes(int flags) =>
      (flags & 0x80) == 0 ? 0 : 3 * (1 << ((flags & 7) + 1));

  final comments = <String>[];
  var pictures = 0;
  var offset = 13 + tableBytes(bytes[10]);

  Uint8List subBlocks() {
    final out = BytesBuilder();
    while (bytes[offset] != 0) {
      final size = bytes[offset];
      out.add(Uint8List.sublistView(bytes, offset + 1, offset + 1 + size));
      offset += 1 + size;
    }
    offset++;
    return out.toBytes();
  }

  while (bytes[offset] != 0x3B) {
    if (bytes[offset] == 0x2C) {
      pictures++;
      offset += 10 + tableBytes(bytes[offset + 9]) + 1;
      subBlocks();
    } else if (bytes[offset] == 0x21) {
      final label = bytes[offset + 1];
      offset += 2;
      final content = subBlocks();
      if (label == 0xFE) comments.add(latin1.decode(content));
    } else {
      throw const FormatException("Unknown GIF block");
    }
  }
  return ImageFacts(
    format: "GIF",
    skip: pictures > 1 ? ConvertSkip.animated : null,
    comments: comments,
  );
}

/// Tags that describe how the pixels are stored in the TIFF file. They are
/// wrong in a JPG. 0x02BC is XMP and 0x8773 is ICC; both have their own place.
const _tiffStorageTags = {
  0x00FE, 0x00FF, 0x0100, 0x0101, 0x0102, 0x0103, 0x0106, 0x010A, 0x0111, //
  0x0115, 0x0116, 0x0117, 0x0118, 0x0119, 0x011C, 0x0120, 0x0121, 0x0122,
  0x0123, 0x0124, 0x0125, 0x013D, 0x0140, 0x0142, 0x0143, 0x0144, 0x0145,
  0x0152, 0x0153, 0x0154, 0x0155, 0x015B, 0x0200, 0x0201, 0x0202, 0x0211,
  0x0212, 0x0213, 0x0214, 0x02BC, 0x8773,
};

ImageFacts _inspectTiff(Uint8List bytes) {
  final exif = img.ExifData();
  // The result of read() is always false in image 4.7.0.
  exif.read(img.InputBuffer(bytes));
  if (exif.directories.isEmpty) {
    return const ImageFacts(format: "TIFF", skip: ConvertSkip.unreadable);
  }
  final main = exif.imageIfd;
  // 0xC612 is the DNG version, 0x014A points to more pictures (RAW files).
  if (main.containsKey(0xC612) || main.containsKey(0x014A)) {
    return const ImageFacts(format: "RAW", skip: ConvertSkip.rawPhoto);
  }
  if (exif.directories.containsKey("ifd1")) {
    return const ImageFacts(format: "TIFF", skip: ConvertSkip.severalPictures);
  }
  if ((main[0x0102]?.toInt() ?? 8) > 8) {
    return const ImageFacts(format: "TIFF", skip: ConvertSkip.highBitDepth);
  }
  if (main[0x0106]?.toInt() == 5) {
    // CMYK, for printers.
    return const ImageFacts(format: "TIFF", skip: ConvertSkip.colourSpace);
  }
  final xmp = main[0x02BC]?.toData();
  _tiffStorageTags.forEach(main.data.remove);
  return ImageFacts(
    format: "TIFF",
    exif: _exifBlock(exif),
    xmp: xmp == null ? null : Uint8List.fromList(xmp),
  );
}

Uint8List _withExifPrefix(Uint8List content) {
  final hasPrefix =
      content.length > 6 &&
      Iterable<int>.generate(6).every((i) => content[i] == _exifPrefix[i]);
  return Uint8List.fromList([if (!hasPrefix) ..._exifPrefix, ...content]);
}

Uint8List _exifBlock(img.ExifData exif) {
  final tiff = img.OutputBuffer();
  exif.write(tiff);
  return Uint8List.fromList([..._exifPrefix, ...tiff.getBytes()]);
}

// ---------------------------------------------------------------------------
// JPEG metadata segments
// ---------------------------------------------------------------------------

/// A JPEG segment holds 65535 bytes, with the 2 bytes of its length.
const _maxSegmentContent = 65533;
const _xmpHeader = "http://ns.adobe.com/xap/1.0/\x00";

/// The metadata of [facts] as JPEG segments, or null when it does not fit.
///
/// The EXIF orientation becomes "upright", because the converted pixels are
/// upright. A source with no EXIF gets [captureTime], so the photo keeps its
/// place in the gallery.
List<Uint8List>? jpegMetadataSegments(ImageFacts facts, DateTime captureTime) {
  final exif = facts.exif ?? _captureTimeBlock(captureTime);
  final xmp = facts.xmp;
  if (exif.length > _maxSegmentContent) return null;
  if (xmp != null && _xmpHeader.length + xmp.length > _maxSegmentContent) {
    return null;
  }
  return [
    exifSegmentUpright(_segment(0xE1, exif)),
    if (xmp != null) _segment(0xE1, [..._xmpHeader.codeUnits, ...xmp]),
    for (final comment in facts.comments)
      for (final part in _parts(utf8.encode(comment))) _segment(0xFE, part),
  ];
}

Iterable<List<int>> _parts(List<int> bytes) sync* {
  for (var i = 0; i < bytes.length; i += _maxSegmentContent) {
    final end = i + _maxSegmentContent;
    yield bytes.sublist(i, end < bytes.length ? end : bytes.length);
  }
}

Uint8List _segment(int marker, List<int> content) {
  final length = content.length + 2;
  return Uint8List.fromList([
    0xFF,
    marker,
    length >> 8,
    length & 0xFF,
    ...content,
  ]);
}

Uint8List _captureTimeBlock(DateTime captureTime) {
  final local = captureTime.toLocal();
  final time = exifDateTimeString(local);
  final offset = exifOffsetString(local.timeZoneOffset);
  final exif = img.ExifData();
  exif.imageIfd[0x0132] = img.IfdValueAscii(time); // DateTime
  exif.exifIfd[0x9003] = img.IfdValueAscii(time); // DateTimeOriginal
  exif.exifIfd[0x9004] = img.IfdValueAscii(time); // DateTimeDigitized
  for (final tag in const [0x9010, 0x9011, 0x9012]) {
    exif.exifIfd[tag] = img.IfdValueAscii(offset);
  }
  return _exifBlock(exif);
}
