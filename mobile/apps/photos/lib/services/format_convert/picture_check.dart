// Offline fork: a second check for the "Convert to JPG and MP4" tool.
//
// The Rust code already measured the fine detail, but with its own decoder.
// This check uses pictures from the Android decoder, and finds what the first
// one cannot see: a wrong rotation, a missing part, or wrong colours in the
// source decode.
//
// Both pictures must be in sRGB. The Flutter engine is not usable for this:
// it converts a HEIF with Display P3 colours, but not a JPG.

import "dart:typed_data";

/// The pictures are decoded to this width and height, whatever their shape.
const kCheckSide = 512;
const _block = 32;

/// The largest permitted difference of a block mean, in steps of 255.
const _maxDifference = 12;

class CheckPicture {
  /// The size of the full picture, upright.
  final int width;
  final int height;

  /// [kCheckSide] x [kCheckSide] pixels, 4 bytes each.
  final Uint8List rgba;

  const CheckPicture({
    required this.width,
    required this.height,
    required this.rgba,
  });
}

/// Compares the mean colour of each block, so that the different scalers of
/// two formats do not count. Null when the pictures are equal.
String? comparePictures(CheckPicture source, CheckPicture jpeg) {
  if (source.width != jpeg.width || source.height != jpeg.height) {
    return "The JPG has another size (${jpeg.width}x${jpeg.height}, "
        "source ${source.width}x${source.height})";
  }
  final a = _blockMeans(source.rgba);
  final b = _blockMeans(jpeg.rgba);
  for (var i = 0; i < a.length; i++) {
    final difference = (a[i] - b[i]).abs();
    if (difference > _maxDifference) {
      return "The JPG shows another picture "
          "(difference ${difference.toStringAsFixed(0)} of 255)";
    }
  }
  return null;
}

Float64List _blockMeans(Uint8List rgba) {
  if (rgba.length != kCheckSide * kCheckSide * 4) {
    throw const FormatException("The device cannot decode the picture");
  }
  const blocks = kCheckSide ~/ _block;
  final means = Float64List(blocks * blocks * 3);
  for (var y = 0; y < kCheckSide; y++) {
    for (var x = 0; x < kCheckSide; x++) {
      final from = (y * kCheckSide + x) * 4;
      final to = (y ~/ _block * blocks + x ~/ _block) * 3;
      for (var c = 0; c < 3; c++) {
        means[to + c] += rgba[from + c] / (_block * _block);
      }
    }
  }
  return means;
}
