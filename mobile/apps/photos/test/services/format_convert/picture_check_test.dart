import "package:flutter_test/flutter_test.dart";
import "package:image/image.dart" as img;
import "package:photos/services/format_convert/picture_check.dart";

img.Image _picture() {
  final image = img.Image(width: 1200, height: 800);
  for (final pixel in image) {
    pixel.setRgb(pixel.x * 255 ~/ 1200, pixel.y * 255 ~/ 800, 90);
  }
  return image;
}

/// As the Android decoder gives it.
CheckPicture _decoded(
  img.Image image, {
  img.Interpolation scaler = img.Interpolation.average,
}) => CheckPicture(
  width: image.width,
  height: image.height,
  rgba: img
      .copyResize(
        image,
        width: kCheckSide,
        height: kCheckSide,
        interpolation: scaler,
      )
      .convert(numChannels: 4)
      .getBytes(),
);

void main() {
  final source = _decoded(_picture());
  String? check(img.Image image) => comparePictures(source, _decoded(image));

  test("accepts the same picture, also from another scaler", () {
    final jpeg = img.decodeJpg(img.encodeJpg(_picture(), quality: 95))!;
    expect(check(jpeg), isNull);
    expect(
      comparePictures(
        source,
        _decoded(jpeg, scaler: img.Interpolation.nearest),
      ),
      isNull,
    );
  });

  test("finds a rotation, a missing part and wrong colours", () {
    expect(check(img.copyRotate(_picture(), angle: 90)), contains("size"));
    expect(
      check(img.copyRotate(_picture(), angle: 180)),
      contains("another picture"),
    );
    final cut = _picture();
    img.fillRect(
      cut,
      x1: 0,
      y1: 700,
      x2: 1199,
      y2: 799,
      color: img.ColorRgb8(128, 128, 128),
    );
    expect(check(cut), contains("another picture"));
    final swapped = _picture();
    for (final pixel in swapped) {
      pixel.setRgb(pixel.b, pixel.g, pixel.r);
    }
    expect(check(swapped), contains("another picture"));
  });
}
