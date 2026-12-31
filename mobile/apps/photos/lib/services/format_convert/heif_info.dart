// Offline fork: reads the structure of a HEIF (HEIC) or AVIF file, for the
// "Convert to JPG and MP4" tool. Nothing is decoded.
//
// This file must stay free of Flutter, plugin and app imports so that the unit
// tests can run it in isolation.
//
// A HEIF file is a list of boxes (ISO 14496-12). The "meta" box lists the
// items (the picture, its tiles, a thumbnail, the EXIF block) and where the
// bytes of each item are. A JPG can keep only the main picture and the
// metadata, so the tool must know what else is in the file.

import "dart:typed_data";

class HeifInfo {
  /// The size of the main picture as a viewer shows it (rotation applied).
  final int width;
  final int height;

  /// "Exif\0\0" and the TIFF block, or null when the file has no EXIF.
  final Uint8List? exif;

  /// The XMP packet, or null.
  final Uint8List? xmp;

  /// Auxiliary pictures: an HDR gain map, a depth map or transparency.
  final bool hasAuxiliaryImages;

  /// More than one main picture (a burst or a collection).
  final bool hasExtraImages;

  /// An image sequence (animation).
  final bool isSequence;

  /// More than 8 bits for each channel, or an HDR transfer curve.
  final bool isHighBitDepth;

  /// The colour space as a number (ISO 23091-2) when the file has no ICC
  /// profile: 1 is sRGB, 12 is Display P3. Null when it is not stated.
  final int? colourPrimaries;

  /// Bytes that belong to no item of the "meta" box, for example the video of
  /// a motion photo.
  final int extraBytes;

  const HeifInfo({
    required this.width,
    required this.height,
    required this.exif,
    required this.xmp,
    required this.hasAuxiliaryImages,
    required this.hasExtraImages,
    required this.isSequence,
    required this.isHighBitDepth,
    required this.colourPrimaries,
    required this.extraBytes,
  });
}

class _Box {
  final String type;

  /// First byte of the box, first byte of its content, first byte after it.
  final int start;
  final int body;
  final int end;

  const _Box(this.type, this.start, this.body, this.end);
}

class _Item {
  final int id;
  final String type;
  final bool isHidden;

  /// For type "mime" only.
  final String? contentType;

  const _Item(this.id, this.type, this.isHidden, this.contentType);
}

class _Extent {
  final int offset;
  final int length;

  const _Extent(this.offset, this.length);
}

const _pictureTypes = {"hvc1", "hev1", "av01", "grid", "iden", "iovl"};
const _heifBrands = {"heic", "heix", "heim", "heis", "mif1", "msf1", "hevc"};
const _sequenceBrands = {"msf1", "hevc", "hevx", "avis"};

/// "HEIF", "AVIF", or null when [bytes] does not start with the file type box
/// of one of them (an MP4 has the same box with other brands).
String? heifFormatOf(Uint8List bytes) {
  if (bytes.length < 16 || _ascii(bytes, 4) != "ftyp") return null;
  final size = ByteData.sublistView(bytes).getUint32(0);
  final brands = <String>{_ascii(bytes, 8)};
  for (var i = 16; i + 4 <= size && i + 4 <= bytes.length; i += 4) {
    brands.add(_ascii(bytes, i));
  }
  if (brands.contains("avif") || brands.contains("avis")) return "AVIF";
  return brands.any(_heifBrands.contains) ? "HEIF" : null;
}

/// Reads a complete HEIF or AVIF file. Null when the file is cut off, is not a HEIF
/// file, or has a structure that this reader does not know. The caller must
/// then leave the file alone.
HeifInfo? parseHeif(Uint8List bytes) {
  if (heifFormatOf(bytes) == null) return null;
  try {
    return _parse(bytes);
  } on RangeError {
    return null;
  } on FormatException {
    return null;
  }
}

HeifInfo? _parse(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);

  // Vendor data after the last box is no box. It counts as extra bytes.
  final top = _boxes(data, 0, bytes.length, tolerateTrailer: true);
  final meta = _find(top, "meta");
  if (meta == null) return null;
  final children = _boxes(data, meta.body + 4, meta.end);

  final primaryBox = _find(children, "pitm");
  final itemsBox = _find(children, "iinf");
  final locationBox = _find(children, "iloc");
  final propertiesBox = _find(children, "iprp");
  if (primaryBox == null ||
      itemsBox == null ||
      locationBox == null ||
      propertiesBox == null) {
    return null;
  }
  final primary = data.getUint8(primaryBox.body) == 0
      ? data.getUint16(primaryBox.body + 4)
      : data.getUint32(primaryBox.body + 4);
  final items = _readItems(data, itemsBox);
  final extents = _readLocations(data, locationBox, _find(children, "idat"));

  // Properties of the main picture.
  final propertyBoxes = _boxes(data, propertiesBox.body, propertiesBox.end);
  final container = _find(propertyBoxes, "ipco");
  if (container == null) return null;
  final properties = _boxes(data, container.body, container.end);
  final primaryProperties = <_Box>[
    for (final box in propertyBoxes)
      if (box.type == "ipma")
        for (final index in _associations(data, box, primary))
          if (index >= 1 && index <= properties.length) properties[index - 1],
  ];
  final sizeBox = _find(primaryProperties, "ispe");
  if (sizeBox == null) return null;
  var width = data.getUint32(sizeBox.body + 4);
  var height = data.getUint32(sizeBox.body + 8);
  final rotation = _find(primaryProperties, "irot");
  if (rotation != null && (data.getUint8(rotation.body) & 1) == 1) {
    (width, height) = (height, width);
  }
  if (width <= 0 || height <= 0) return null;

  var isHighBitDepth = false;
  int? colourPrimaries;
  var hasIccProfile = false;
  for (final box in properties) {
    if (box.type == "pixi") {
      final channels = data.getUint8(box.body + 4);
      for (var i = 0; i < channels; i++) {
        if (data.getUint8(box.body + 5 + i) > 8) isHighBitDepth = true;
      }
    } else if (box.type == "hvcC") {
      // bit_depth_luma_minus8 is in the low 3 bits of byte 17.
      if ((data.getUint8(box.body + 17) & 0x07) > 0) isHighBitDepth = true;
    } else if (box.type == "colr") {
      final kind = _ascii(bytes, box.body);
      if (kind == "nclx") {
        final primaries = data.getUint16(box.body + 4);
        final transfer = data.getUint16(box.body + 6);
        if (transfer == 16 || transfer == 18) isHighBitDepth = true;
        // 2 is "not stated".
        if (primaries != 2) colourPrimaries = primaries;
      } else {
        hasIccProfile = true;
      }
    }
  }

  // Which pictures are parts, thumbnails or helpers of another one.
  final dependent = <int>{};
  final references = _find(children, "iref");
  if (references != null) {
    final wide = data.getUint8(references.body) != 0;
    int id(int offset) =>
        wide ? data.getUint32(offset) : data.getUint16(offset);
    final step = wide ? 4 : 2;
    for (final box in _boxes(data, references.body + 4, references.end)) {
      if (box.type == "thmb" || box.type == "auxl") {
        dependent.add(id(box.body));
      } else if (box.type == "dimg") {
        final count = data.getUint16(box.body + step);
        for (var i = 0; i < count; i++) {
          dependent.add(id(box.body + step + 2 + i * step));
        }
      }
    }
  }
  final hasExtraImages = items.any(
    (item) =>
        item.id != primary &&
        !item.isHidden &&
        _pictureTypes.contains(item.type) &&
        !dependent.contains(item.id),
  );

  // Every byte that no item and no known structure needs.
  final accounted = <_Extent>[
    for (final list in extents.values) ...list,
    for (final box in top)
      if (box.type == "ftyp" || box.type == "meta" || box.type == "free")
        _Extent(box.start, box.end - box.start)
      else if (box.type == "mdat")
        _Extent(box.start, box.body - box.start),
  ];

  return HeifInfo(
    width: width,
    height: height,
    exif: _readExif(bytes, items, extents),
    xmp: _readXmp(bytes, items, extents),
    hasAuxiliaryImages:
        properties.any((box) => box.type == "auxC") ||
        items.any((item) => item.type == "tmap"),
    hasExtraImages: hasExtraImages,
    isSequence:
        _sequenceBrands.contains(_ascii(bytes, 8)) ||
        _find(top, "moov") != null,
    isHighBitDepth: isHighBitDepth,
    colourPrimaries: hasIccProfile ? null : colourPrimaries,
    extraBytes: bytes.length - _coveredBytes(accounted),
  );
}

/// The number of different bytes in [extents]. Two items can share bytes.
int _coveredBytes(List<_Extent> extents) {
  extents.sort((a, b) => a.offset.compareTo(b.offset));
  var covered = 0;
  var position = 0;
  for (final extent in extents) {
    final end = extent.offset + extent.length;
    if (end <= position) continue;
    covered += end - (extent.offset > position ? extent.offset : position);
    position = end;
  }
  return covered;
}

Uint8List? _readExif(
  Uint8List bytes,
  List<_Item> items,
  Map<int, List<_Extent>> extents,
) {
  for (final item in items) {
    if (item.type != "Exif") continue;
    final block = _itemBytes(bytes, extents[item.id]);
    if (block.length < 12) continue;
    // The first 4 bytes say how far the TIFF header is from byte 4.
    final tiff = 4 + ByteData.sublistView(block).getUint32(0);
    if (tiff + 8 > block.length) continue;
    final order = String.fromCharCodes(block, tiff, tiff + 2);
    if (order != "II" && order != "MM") continue;
    return Uint8List.fromList([
      ..."Exif".codeUnits,
      0,
      0,
      ...Uint8List.sublistView(block, tiff),
    ]);
  }
  return null;
}

Uint8List? _readXmp(
  Uint8List bytes,
  List<_Item> items,
  Map<int, List<_Extent>> extents,
) {
  for (final item in items) {
    if (item.type != "mime" || item.contentType != "application/rdf+xml") {
      continue;
    }
    final block = _itemBytes(bytes, extents[item.id]);
    if (block.isNotEmpty) return block;
  }
  return null;
}

Uint8List _itemBytes(Uint8List bytes, List<_Extent>? extents) {
  final out = BytesBuilder();
  for (final extent in extents ?? const <_Extent>[]) {
    final end = extent.offset + extent.length;
    if (end > bytes.length) {
      throw const FormatException("An item is cut off");
    }
    out.add(Uint8List.sublistView(bytes, extent.offset, end));
  }
  return out.toBytes();
}

String _ascii(Uint8List bytes, int offset) =>
    String.fromCharCodes(bytes, offset, offset + 4);

_Box? _find(List<_Box> boxes, String type) {
  for (final box in boxes) {
    if (box.type == type) return box;
  }
  return null;
}

List<_Box> _boxes(
  ByteData data,
  int start,
  int end, {
  bool tolerateTrailer = false,
}) {
  final boxes = <_Box>[];
  var offset = start;
  while (offset + 8 <= end) {
    var size = data.getUint32(offset);
    final type = String.fromCharCodes([
      for (var i = 4; i < 8; i++) data.getUint8(offset + i),
    ]);
    var header = 8;
    if (size == 1) {
      size = data.getUint64(offset + 8);
      header = 16;
    } else if (size == 0) {
      size = end - offset;
    }
    if (size < header || offset + size > end) {
      if (tolerateTrailer && boxes.isNotEmpty) break;
      throw const FormatException("A box does not fit in the file");
    }
    boxes.add(_Box(type, offset, offset + header, offset + size));
    offset += size;
  }
  return boxes;
}

List<_Item> _readItems(ByteData data, _Box box) {
  final wideCount = data.getUint8(box.body) != 0;
  final entries = _boxes(data, box.body + (wideCount ? 8 : 6), box.end);
  final items = <_Item>[];
  for (final entry in entries) {
    if (entry.type != "infe") continue;
    final version = data.getUint8(entry.body);
    if (version < 2) continue;
    final isHidden = (data.getUint8(entry.body + 3) & 1) == 1;
    final idSize = version == 2 ? 2 : 4;
    final id = version == 2
        ? data.getUint16(entry.body + 4)
        : data.getUint32(entry.body + 4);
    final typeOffset = entry.body + 4 + idSize + 2;
    final type = String.fromCharCodes([
      for (var i = 0; i < 4; i++) data.getUint8(typeOffset + i),
    ]);
    String? contentType;
    if (type == "mime") {
      // The item name, then the content type. Each one ends with a zero.
      final fields = String.fromCharCodes([
        for (var i = typeOffset + 4; i < entry.end; i++) data.getUint8(i),
      ]).split("\x00");
      if (fields.length > 1) contentType = fields[1];
    }
    items.add(_Item(id, type, isHidden, contentType));
  }
  return items;
}

/// Item ID to the file ranges of its bytes.
Map<int, List<_Extent>> _readLocations(ByteData data, _Box box, _Box? idat) {
  final version = data.getUint8(box.body);
  var offset = box.body + 4;

  int read(int size) {
    final value = switch (size) {
      0 => 0,
      2 => data.getUint16(offset),
      4 => data.getUint32(offset),
      8 => data.getUint64(offset),
      _ => throw const FormatException("Unknown field size"),
    };
    offset += size;
    return value;
  }

  final sizes = read(2);
  final offsetSize = sizes >> 12;
  final lengthSize = (sizes >> 8) & 0x0F;
  final baseSize = (sizes >> 4) & 0x0F;
  final indexSize = version == 0 ? 0 : sizes & 0x0F;
  final count = read(version < 2 ? 2 : 4);
  final locations = <int, List<_Extent>>{};
  for (var i = 0; i < count; i++) {
    final id = read(version < 2 ? 2 : 4);
    final method = version == 0 ? 0 : read(2) & 0x0F;
    read(2); // data reference index
    final base = read(baseSize);
    final extentCount = read(2);
    final extents = <_Extent>[];
    for (var j = 0; j < extentCount; j++) {
      read(indexSize);
      final start = base + read(offsetSize);
      final length = read(lengthSize);
      if (method == 0) {
        extents.add(_Extent(start, length));
      } else if (method == 1 && idat != null) {
        extents.add(_Extent(idat.body + start, length));
      }
    }
    locations[id] = extents;
  }
  return locations;
}

/// The property numbers (from 1) of [item].
List<int> _associations(ByteData data, _Box box, int item) {
  final version = data.getUint8(box.body);
  final wideIndex = (data.getUint8(box.body + 3) & 1) == 1;
  final count = data.getUint32(box.body + 4);
  var offset = box.body + 8;
  final result = <int>[];
  for (var i = 0; i < count; i++) {
    final id = version == 0 ? data.getUint16(offset) : data.getUint32(offset);
    offset += version == 0 ? 2 : 4;
    final associations = data.getUint8(offset++);
    for (var j = 0; j < associations; j++) {
      final int index;
      if (wideIndex) {
        index = data.getUint16(offset) & 0x7FFF;
        offset += 2;
      } else {
        index = data.getUint8(offset++) & 0x7F;
      }
      if (id == item) result.add(index);
    }
  }
  return result;
}
