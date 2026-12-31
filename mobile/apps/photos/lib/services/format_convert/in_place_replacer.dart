// Offline fork: replaces the content of a file and renames it, in place, so
// that a crash or a full disk never costs the original.
//
// Only dart:io, so that the unit tests can run it on real files.
//
// The order:
//   1. Copy the original to a private folder and write a journal.
//   2. Write the new content into the original file.
//   3. Rename the file (for example a.heic to a.jpg).
//   4. Compare the file with the new content, byte by byte.
//   5. Remove the journal, then the copy.
// A failure in 2 to 4 puts the original back. If the app stops in between,
// the journal is still there, and [recoverSync] puts the original back at the
// next start.
//
// The content changes in the same file, with no new file beside it, because
// Android then keeps the media ID, and the face data of the app hangs on it.

import "dart:convert";
import "dart:io";
import "dart:typed_data";

import "package:path/path.dart" as p;

class ReplaceException implements Exception {
  final String message;

  const ReplaceException(this.message);

  @override
  String toString() => message;
}

/// What the file system said about the original when it was read.
class SourceStamp {
  final int length;
  final DateTime modified;

  const SourceStamp({required this.length, required this.modified});

  static SourceStamp ofSync(String path) {
    final stat = File(path).statSync();
    if (stat.type != FileSystemEntityType.file) {
      throw const ReplaceException("The file is not there any more");
    }
    return SourceStamp(length: stat.size, modified: stat.modified);
  }

  bool matches(SourceStamp other) =>
      length == other.length && modified == other.modified;
}

class InPlaceReplacer {
  /// A private folder of the app. Not the cache: Android can clear that.
  final Directory folder;

  /// For tests: called before each step with its number.
  final void Function(int step)? onStep;

  InPlaceReplacer(this.folder, {this.onStep});

  File get _journal => File(p.join(folder.path, "journal.json"));

  File get _backup => File(p.join(folder.path, "original.bak"));

  /// Replaces [source] with the content of [newContent] and gives it the name
  /// [target] in the same folder. The modification time stays.
  void replaceSync({
    required String source,
    required String target,
    required String newContent,
    required SourceStamp stamp,
  }) {
    if (p.dirname(source) != p.dirname(target)) {
      throw const ReplaceException("The folder must not change");
    }
    folder.createSync(recursive: true);
    if (_journal.existsSync()) {
      throw const ReplaceException("An earlier replacement is not complete");
    }
    if (!SourceStamp.ofSync(source).matches(stamp)) {
      throw const ReplaceException("The file changed during the conversion");
    }
    if (target != source && File(target).existsSync()) {
      throw const ReplaceException("The new name is in use");
    }

    onStep?.call(1);
    _copySync(source, _backup.path);
    if (_backup.lengthSync() != stamp.length) {
      throw const ReplaceException("The safety copy is not complete");
    }
    _writeJournalSync(source, target, stamp);

    try {
      onStep?.call(2);
      _copySync(newContent, source);
      onStep?.call(3);
      if (target != source) File(source).renameSync(target);
      onStep?.call(4);
      if (!_sameContentSync(target, newContent)) {
        throw const ReplaceException("The new file is not complete");
      }
      File(target).setLastModifiedSync(stamp.modified);
    } catch (_) {
      _restoreSync(source, target, stamp);
      rethrow;
    }
    onStep?.call(5);
    _journal.deleteSync();
    _backup.deleteSync();
  }

  /// Puts the original back when the app stopped during a replacement.
  /// Returns the path of the original, or null when there was nothing to do.
  String? recoverSync() {
    if (!_journal.existsSync()) {
      // No replacement had started, or the last one was complete.
      if (_backup.existsSync()) _backup.deleteSync();
      return null;
    }
    final data = jsonDecode(_journal.readAsStringSync()) as Map;
    final source = data["source"] as String;
    _restoreSync(
      source,
      data["target"] as String,
      SourceStamp(
        length: data["length"] as int,
        modified: DateTime.fromMicrosecondsSinceEpoch(data["modified"] as int),
      ),
    );
    return source;
  }

  /// The journal and the copy stay when this throws, so that a later
  /// [recoverSync] can try again.
  void _restoreSync(String source, String target, SourceStamp stamp) {
    if (_backup.lengthSync() != stamp.length) {
      throw const ReplaceException("The safety copy is damaged");
    }
    if (target != source &&
        !File(source).existsSync() &&
        File(target).existsSync()) {
      File(target).renameSync(source);
    }
    _copySync(_backup.path, source);
    if (!_sameContentSync(source, _backup.path)) {
      throw const ReplaceException("The original could not be put back");
    }
    File(source).setLastModifiedSync(stamp.modified);
    _journal.deleteSync();
    _backup.deleteSync();
  }

  void _writeJournalSync(String source, String target, SourceStamp stamp) {
    // A rename is one step, so the journal is never half written.
    final draft = File("${_journal.path}.tmp");
    draft.writeAsStringSync(
      jsonEncode({
        "source": source,
        "target": target,
        "length": stamp.length,
        "modified": stamp.modified.microsecondsSinceEpoch,
      }),
      flush: true,
    );
    draft.renameSync(_journal.path);
  }
}

const _chunk = 1024 * 1024;

/// Writes the content of [from] into [to] and waits until it is on the disk.
void _copySync(String from, String to) {
  final input = File(from).openSync();
  try {
    final output = File(to).openSync(mode: FileMode.write);
    try {
      final buffer = Uint8List(_chunk);
      for (
        var count = input.readIntoSync(buffer);
        count > 0;
        count = input.readIntoSync(buffer)
      ) {
        output.writeFromSync(buffer, 0, count);
      }
      output.flushSync();
    } finally {
      output.closeSync();
    }
  } finally {
    input.closeSync();
  }
}

bool _sameContentSync(String a, String b) {
  if (File(a).lengthSync() != File(b).lengthSync()) return false;
  final first = File(a).openSync();
  try {
    final second = File(b).openSync();
    try {
      while (true) {
        final x = first.readSync(_chunk);
        final y = second.readSync(_chunk);
        if (x.length != y.length) return false;
        if (x.isEmpty) return true;
        for (var i = 0; i < x.length; i++) {
          if (x[i] != y[i]) return false;
        }
      }
    } finally {
      second.closeSync();
    }
  } finally {
    first.closeSync();
  }
}

/// "a.heic" becomes "a.jpg", or "a (1).jpg" when that name is in use.
/// [extension] has the dot. A file that has the extension keeps its name.
String freeTargetSync(String source, String extension) {
  if (p.extension(source).toLowerCase() == extension) return source;
  final base = p.withoutExtension(source);
  for (var i = 0; i < 1000; i++) {
    final target = "$base${i == 0 ? "" : " ($i)"}$extension";
    if (!File(target).existsSync()) return target;
  }
  throw const ReplaceException("No free file name");
}
