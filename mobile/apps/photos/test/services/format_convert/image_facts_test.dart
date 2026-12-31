import "dart:convert";
import "dart:io";
import "dart:typed_data";

import "package:flutter_test/flutter_test.dart";
import "package:image/image.dart" as img;
import "package:photos/services/format_convert/image_facts.dart";
import "package:photos/services/image_compress_core.dart"
    show jpegWithExifSegments;

import "heif_test_file.dart";

final _time = DateTime(2024, 3, 9, 18, 5, 42);

Uint8List _tiffBlock({int orientation = 6}) {
  final exif = img.ExifData();
  exif.imageIfd.orientation = orientation;
  exif.imageIfd[0x010F] = img.IfdValueAscii("TestMake");
  exif.exifIfd[0x9003] = img.IfdValueAscii("2020:01:02 03:04:05");
  final out = img.OutputBuffer();
  exif.write(out);
  return Uint8List.fromList(out.getBytes());
}

img.Image _picture() => img.Image(width: 20, height: 10);

Uint8List _pngWith(List<(String, List<int>)> chunks) {
  final png = img.encodePng(_picture());
  final out = BytesBuilder()..add(png.sublist(0, 33)); // signature, IHDR
  for (final (type, content) in chunks) {
    out
      ..add([0, 0, content.length >> 8, content.length & 0xFF])
      ..add(type.codeUnits)
      ..add(content)
      ..add([0, 0, 0, 0]);
  }
  out.add(png.sublist(33));
  return out.toBytes();
}

Uint8List _webpWith(List<(String, List<int>)> chunks) {
  final body = BytesBuilder()..add("WEBP".codeUnits);
  for (final (type, content) in chunks) {
    body
      ..add(type.codeUnits)
      ..add([content.length & 0xFF, content.length >> 8, 0, 0])
      ..add(content)
      ..add([if (content.length.isOdd) 0]);
  }
  final bytes = body.toBytes();
  return Uint8List.fromList([
    ..."RIFF".codeUnits,
    bytes.length & 0xFF,
    bytes.length >> 8,
    0,
    0,
    ...bytes,
  ]);
}

/// The metadata of the JPG that a source with [facts] becomes.
img.ExifData _exifOfResult(ImageFacts facts) {
  final jpeg = jpegWithExifSegments(
    img.encodeJpg(_picture()),
    jpegMetadataSegments(facts, _time)!,
  )!;
  expect(img.decodeJpg(jpeg)!.width, 20);
  return img.decodeJpgExif(jpeg)!;
}

void _expectKept(ImageFacts facts) {
  expect(facts.skip, isNull);
  final exif = _exifOfResult(facts);
  expect(exif.imageIfd[0x010F].toString(), "TestMake");
  expect(exif.exifIfd[0x9003].toString(), "2020:01:02 03:04:05");
  // The converted pixels are upright.
  expect(exif.imageIfd.orientation, 1);
}

ImageFacts _inspect(Uint8List bytes, [String path = "/a/b.x"]) =>
    inspectImage(bytes, path: path);

void main() {
  group("metadata goes into the JPG", () {
    final xmp = utf8.encode("<x:xmpmeta/>");

    test("HEIF", () {
      final facts = _inspect(buildHeif(exifTiff: _tiffBlock(), xmp: xmp));
      expect(facts.format, "HEIF");
      _expectKept(facts);
      expect(facts.xmp, xmp);
    });

    test("PNG", () {
      final facts = _inspect(
        _pngWith([
          ("eXIf", _tiffBlock()),
          ("tEXt", latin1.encode("Software\x00Test é")),
          ("zTXt", [...latin1.encode("Note\x00\x00"), ...zlib.encode(xmp)]),
          (
            "iTXt",
            [...latin1.encode("XML:com.adobe.xmp\x00\x00\x00\x00\x00"), ...xmp],
          ),
          (
            "iTXt",
            [
              ...latin1.encode("Title\x00\x01\x00en\x00x\x00"),
              ...zlib.encode(xmp),
            ],
          ),
        ]),
      );
      expect(facts.format, "PNG");
      _expectKept(facts);
      expect(facts.xmp, xmp);
      expect(facts.comments, [
        "Software: Test é",
        "Note: <x:xmpmeta/>",
        "Title: <x:xmpmeta/>",
      ]);
    });

    test("WebP, with and without the prefix", () {
      for (final prefix in ["", "Exif\x00\x00"]) {
        final facts = _inspect(
          _webpWith([
            ("VP8 ", [1, 2, 3]),
            ("EXIF", [...prefix.codeUnits, ..._tiffBlock()]),
            ("XMP ", xmp),
          ]),
        );
        expect(facts.format, "WebP");
        _expectKept(facts);
        expect(facts.xmp, xmp);
      }
    });

    test("TIFF, without the tags that describe the TIFF storage", () {
      final exif = img.ExifData();
      exif.imageIfd[0x0100] = img.IfdValueShort(20);
      exif.imageIfd[0x0111] = img.IfdValueLong(8);
      exif.imageIfd[0x010F] = img.IfdValueAscii("TestMake");
      exif.imageIfd.orientation = 6;
      exif.exifIfd[0x9003] = img.IfdValueAscii("2020:01:02 03:04:05");
      final out = img.OutputBuffer();
      exif.write(out);
      final facts = _inspect(Uint8List.fromList(out.getBytes()));
      expect(facts.format, "TIFF");
      _expectKept(facts);
      expect(_exifOfResult(facts).imageIfd.containsKey(0x0111), isFalse);
    });

    test("a source without EXIF gets the time of the gallery", () {
      final exif = _exifOfResult(_inspect(img.encodeBmp(_picture())));
      expect(exif.exifIfd[0x9003].toString(), "2024:03:09 18:05:42");
    });

    test("metadata that does not fit gives null", () {
      final facts = ImageFacts(format: "HEIF", exif: Uint8List(70000));
      expect(jpegMetadataSegments(facts, _time), isNull);
    });
  });

  group("a file that a JPG cannot replace", () {
    test("animations", () {
      final animation = _picture()..addFrame(_picture());
      expect(_inspect(img.encodeGif(animation)).skip, ConvertSkip.animated);
      expect(_inspect(img.encodeGif(_picture())).skip, isNull);
      expect(_inspect(img.encodePng(animation)).skip, ConvertSkip.animated);
      expect(
        _inspect(
          _webpWith([
            ("ANIM", [0, 0]),
          ]),
        ).skip,
        ConvertSkip.animated,
      );
    });

    test("HDR, bursts and other colour spaces", () {
      expect(_inspect(buildHeif(bitDepth: 10)).skip, ConvertSkip.highBitDepth);
      expect(
        _inspect(buildHeif(extraPicture: true)).skip,
        ConvertSkip.severalPictures,
      );
      expect(
        _inspect(buildHeif(transfer: 13, primaries: 9)).skip,
        ConvertSkip.colourSpace,
      );
      final p3 = _inspect(buildHeif(transfer: 13, primaries: 12));
      expect(p3.skip, isNull);
      expect(p3.isDisplayP3, isTrue);
    });

    test("a PNG with 16 bits, HDR or Display P3", () {
      final deep = img.Image(width: 4, height: 4, format: img.Format.uint16);
      expect(_inspect(img.encodePng(deep)).skip, ConvertSkip.highBitDepth);
      ImageFacts withColours(List<int> cicp) =>
          _inspect(_pngWith([("cICP", cicp)]));
      expect(withColours([9, 16, 0, 1]).skip, ConvertSkip.highBitDepth);
      expect(withColours([9, 13, 0, 1]).skip, ConvertSkip.colourSpace);
      expect(withColours([12, 13, 0, 1]).skip, isNull);
      expect(withColours([12, 13, 0, 1]).isDisplayP3, isTrue);
    });

    test("gain maps and motion videos are reported apart", () {
      for (final bytes in [
        buildHeif(auxiliaryType: "urn:x"),
        buildHeif(motionVideo: true),
      ]) {
        final facts = _inspect(bytes);
        expect(facts.skip, isNull);
        expect(facts.hasExtraData, isTrue);
      }
      expect(
        _inspect(buildHeif(vendorTrailerBytes: 200)).hasExtraData,
        isFalse,
      );
    });

    test("RAW photos, by name and by content", () {
      final exif = img.ExifData();
      exif.imageIfd[0xC612] = img.IfdValueLong(1);
      final out = img.OutputBuffer();
      exif.write(out);
      final tiff = Uint8List.fromList(out.getBytes());
      expect(_inspect(tiff).skip, ConvertSkip.rawPhoto);
      expect(
        _inspect(img.encodeJpg(_picture()), "/a/B.DNG").skip,
        ConvertSkip.rawPhoto,
      );
    });

    test("cut and unknown files", () {
      final png = _pngWith([("eXIf", _tiffBlock())]);
      expect(
        _inspect(Uint8List.sublistView(png, 0, png.length - 20)).skip,
        ConvertSkip.unreadable,
      );
      final heif = buildHeif();
      expect(
        _inspect(Uint8List.sublistView(heif, 0, 90)).skip,
        ConvertSkip.unreadable,
      );
      final gif = img.encodeGif(_picture());
      expect(
        _inspect(Uint8List.sublistView(gif, 0, gif.length - 5)).skip,
        ConvertSkip.unreadable,
      );
      expect(
        _inspect(Uint8List.fromList([1, 2, 3])).skip,
        ConvertSkip.unknownFormat,
      );
    });
  });
}
