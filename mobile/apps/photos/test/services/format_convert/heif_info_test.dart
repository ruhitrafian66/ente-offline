import "dart:typed_data";

import "package:flutter_test/flutter_test.dart";
import "package:photos/services/format_convert/heif_info.dart";

import "heif_test_file.dart";

/// A TIFF block with one orientation tag.
final _tiff = Uint8List.fromList([
  ..."II".codeUnits, 42, 0, 8, 0, 0, 0, //
  1, 0, 0x12, 0x01, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0, 0, 0, 0, 0,
]);

void main() {
  test("reads the size, the rotation and the EXIF block", () {
    final info = parseHeif(buildHeif(rotation: 1, exifTiff: _tiff))!;
    expect((info.width, info.height), (120, 160));
    expect(info.exif, [..."Exif\x00\x00".codeUnits, ..._tiff]);
    expect(info.hasAuxiliaryImages, isFalse);
    expect(info.hasExtraImages, isFalse);
    expect(info.isSequence, isFalse);
    expect(info.isHighBitDepth, isFalse);
    expect(info.colourPrimaries, isNull);
    expect(info.xmp, isNull);
    expect(info.extraBytes, 0);
  });

  test("a half turn keeps the shape", () {
    final info = parseHeif(buildHeif(rotation: 2))!;
    expect((info.width, info.height), (160, 120));
    expect(info.exif, isNull);
  });

  test("finds what a re-encode would delete", () {
    expect(
      parseHeif(
        buildHeif(auxiliaryType: "urn:com:apple:photo:2020:aux:hdrgainmap"),
      )!.hasAuxiliaryImages,
      isTrue,
    );
    expect(parseHeif(buildHeif(extraPicture: true))!.hasExtraImages, isTrue);
    expect(parseHeif(buildHeif(thumbnail: true))!.hasExtraImages, isFalse);
    expect(parseHeif(buildHeif(brand: "hevc"))!.isSequence, isTrue);
    expect(
      parseHeif(buildHeif(motionVideo: true))!.extraBytes,
      greaterThan(200 * 1024),
    );
    expect(parseHeif(buildHeif(vendorTrailerBytes: 300))!.extraBytes, 300);
  });

  test("reads the colour format", () {
    expect(parseHeif(buildHeif(bitDepth: 10))!.isHighBitDepth, isTrue);
    expect(parseHeif(buildHeif(transfer: 16))!.isHighBitDepth, isTrue);
    expect(parseHeif(buildHeif(transfer: 13))!.isHighBitDepth, isFalse);
    expect(parseHeif(buildHeif(transfer: 13))!.colourPrimaries, 1);
    expect(
      parseHeif(buildHeif(transfer: 13, primaries: 12))!.colourPrimaries,
      12,
    );
    // An ICC profile wins over the number.
    expect(
      parseHeif(
        buildHeif(transfer: 13, primaries: 12, iccProfile: true),
      )!.colourPrimaries,
      isNull,
    );
  });

  test("reads the XMP packet", () {
    final xmp = Uint8List.fromList("<x:xmpmeta/>".codeUnits);
    expect(parseHeif(buildHeif(xmp: xmp))!.xmp, xmp);
  });

  test("gives null for a cut file and for other data", () {
    final heif = buildHeif(exifTiff: _tiff);
    expect(parseHeif(Uint8List.sublistView(heif, 0, 100)), isNull);
    expect(parseHeif(Uint8List(0)), isNull);
    expect(parseHeif(Uint8List.fromList(List.filled(500, 7))), isNull);
  });

  test("a cut inside the EXIF block gives null", () {
    final heif = buildHeif(exifTiff: _tiff);
    // The EXIF block is the last data in the file.
    expect(parseHeif(Uint8List.sublistView(heif, 0, heif.length - 4)), isNull);
  });

  test("tells HEIF, AVIF and MP4 apart", () {
    expect(heifFormatOf(buildHeif()), "HEIF");
    expect(heifFormatOf(buildHeif(brand: "avif")), "AVIF");
    expect(
      heifFormatOf(
        Uint8List.fromList(
          "\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00isommp42".codeUnits,
        ),
      ),
      isNull,
    );
  });
}
