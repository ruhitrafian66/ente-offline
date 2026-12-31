import "dart:typed_data";

/// Builds a small file with the structure of a HEIF file. [payload] is the
/// data of the main picture; the tests put any bytes there.
Uint8List buildHeif({
  int width = 160,
  int height = 120,
  Uint8List? payload,
  Uint8List? exifTiff,
  int rotation = 0,
  String brand = "heic",
  String? auxiliaryType,
  bool extraPicture = false,
  bool thumbnail = false,
  int bitDepth = 8,
  bool iccProfile = false,
  int? transfer,
  int primaries = 1,
  Uint8List? xmp,
  bool motionVideo = false,
  int vendorTrailerBytes = 0,
}) {
  final picture = payload ?? Uint8List.fromList(List.filled(100, 1));
  final exifItem = exifTiff == null
      ? null
      : _bytes([_u32(6), "Exif\x00\x00".codeUnits, exifTiff]);
  final second = Uint8List.fromList(List.filled(50, 2));

  final itemData = <int, Uint8List>{1: picture};
  final infe = <List<int>>[_infe(1, "hvc1")];
  if (exifItem != null) {
    itemData[2] = exifItem;
    infe.add(_infe(2, "Exif", hidden: true));
  }
  if (extraPicture || thumbnail) {
    itemData[3] = second;
    infe.add(_infe(3, "hvc1"));
  }
  if (xmp != null) {
    itemData[4] = xmp;
    infe.add(
      _box("infe", [
        [2, 0, 0, 1],
        _u16(4),
        _u16(0),
        "mime".codeUnits,
        "\x00application/rdf+xml\x00".codeUnits,
      ]),
    );
  }

  final properties = <List<int>>[
    _box("ispe", [_u32(0), _u32(width), _u32(height)]),
    _box("irot", [
      [rotation],
    ]),
    _box("pixi", [
      _u32(0),
      [3, bitDepth, bitDepth, bitDepth],
    ]),
    if (auxiliaryType != null)
      _box("auxC", [
        _u32(0),
        auxiliaryType.codeUnits,
        [0],
      ]),
    if (iccProfile) _box("colr", ["prof".codeUnits, List.filled(20, 0)]),
    if (transfer != null)
      _box("colr", [
        "nclx".codeUnits,
        _u16(primaries),
        _u16(transfer),
        _u16(1),
        [0x80],
      ]),
  ];

  List<int> meta(int dataStart) {
    var position = dataStart;
    final locations = <int>[];
    for (final entry in itemData.entries) {
      locations
        ..addAll(_u16(entry.key))
        ..addAll(_u16(0))
        ..addAll(_u16(1))
        ..addAll(_u32(position))
        ..addAll(_u32(entry.value.length));
      position += entry.value.length;
    }
    return _box("meta", [
      _u32(0),
      _box("pitm", [_u32(0), _u16(1)]),
      _box("iinf", [_u32(0), _u16(infe.length), ...infe]),
      if (thumbnail)
        _box("iref", [
          _u32(0),
          _box("thmb", [_u16(3), _u16(1), _u16(1)]),
        ]),
      _box("iprp", [
        _box("ipco", properties),
        _box("ipma", [
          _u32(0),
          _u32(1),
          _u16(1),
          [3, 1, 2, 3],
        ]),
      ]),
      _box("iloc", [
        _u32(0),
        [0x44, 0x00],
        _u16(itemData.length),
        locations,
      ]),
    ]);
  }

  final ftyp = _box("ftyp", [brand.codeUnits, _u32(0), "mif1".codeUnits]);
  final start = ftyp.length + meta(0).length + 8;
  return _bytes([
    ftyp,
    meta(start),
    _box("mdat", itemData.values.toList()),
    if (motionVideo) _box("mpvd", [List.filled(200 * 1024, 9)]),
    List.filled(vendorTrailerBytes, 0xEE),
  ]);
}

/// The data of the main picture of a [buildHeif] file.
Uint8List heifPayload(Uint8List heif) {
  final marker = "mdat".codeUnits;
  for (var i = 4; i < heif.length - 4; i++) {
    if (List.generate(4, (j) => heif[i + j] == marker[j]).every((e) => e)) {
      final size = ByteData.sublistView(heif).getUint32(i - 4);
      return Uint8List.sublistView(heif, i + 4, i - 4 + size);
    }
  }
  throw StateError("No data box");
}

List<int> _infe(int id, String type, {bool hidden = false}) => _box("infe", [
  [2, 0, 0, hidden ? 1 : 0],
  _u16(id),
  _u16(0),
  type.codeUnits,
  [0],
]);

Uint8List _box(String type, List<List<int>> content) {
  final length = content.fold(8, (sum, part) => sum + part.length);
  return _bytes([_u32(length), type.codeUnits, ...content]);
}

Uint8List _bytes(List<List<int>> parts) =>
    Uint8List.fromList([for (final part in parts) ...part]);

List<int> _u16(int value) => [value >> 8, value & 0xFF];

List<int> _u32(int value) => [
  (value >> 24) & 0xFF,
  (value >> 16) & 0xFF,
  (value >> 8) & 0xFF,
  value & 0xFF,
];
