import "dart:io";
import "dart:typed_data";

import "package:flutter_test/flutter_test.dart";
import "package:path/path.dart" as p;
import "package:photos/services/format_convert/in_place_replacer.dart";

class _Crash implements Exception {}

void main() {
  late Directory root;
  late Directory work;
  late String source;
  late String target;
  late String newContent;
  final original = Uint8List.fromList(List.generate(3000000, (i) => i % 251));
  final converted = Uint8List.fromList(List.generate(4000000, (i) => i % 241));
  final modified = DateTime(2024, 3, 9, 18, 5, 42);

  setUp(() {
    root = Directory.systemTemp.createTempSync("replacer_test");
    work = Directory(p.join(root.path, "work"));
    source = p.join(root.path, "a.heic");
    target = p.join(root.path, "a.jpg");
    newContent = p.join(root.path, "new.tmp");
    File(source)
      ..writeAsBytesSync(original)
      ..setLastModifiedSync(modified);
    File(newContent).writeAsBytesSync(converted);
  });

  tearDown(() => root.deleteSync(recursive: true));

  void replace(InPlaceReplacer replacer, {String? to}) => replacer.replaceSync(
    source: source,
    target: to ?? target,
    newContent: newContent,
    stamp: SourceStamp.ofSync(source),
  );

  void expectOriginal() {
    expect(File(source).readAsBytesSync(), original);
    expect(File(source).lastModifiedSync(), modified);
    expect(File(target).existsSync(), isFalse);
  }

  test("replaces the content, the name, and keeps the time", () {
    replace(InPlaceReplacer(work));
    expect(File(source).existsSync(), isFalse);
    expect(File(target).readAsBytesSync(), converted);
    expect(File(target).lastModifiedSync(), modified);
    expect(work.listSync(), isEmpty);
  });

  test("replaces a file that keeps its name", () {
    replace(InPlaceReplacer(work), to: source);
    expect(File(source).readAsBytesSync(), converted);
    expect(work.listSync(), isEmpty);
  });

  for (var step = 1; step <= 5; step++) {
    test("an error at step $step leaves one good file", () {
      final replacer = InPlaceReplacer(
        work,
        onStep: (current) {
          if (current == step) throw _Crash();
        },
      );
      expect(() => replace(replacer), throwsA(isA<_Crash>()));
      if (step < 5) {
        expectOriginal();
      } else {
        // The new file was complete; only the clean-up is missing.
        expect(File(target).readAsBytesSync(), converted);
        InPlaceReplacer(work).recoverSync();
        expectOriginal();
      }
    });
  }

  // A killed app runs no error handling, so the state on the disk is copied
  // at the start of the step and put back afterwards.
  for (var step = 2; step <= 4; step++) {
    test("recovers when the app is killed at step $step", () {
      final frozen = Directory(p.join(root.path, "frozen"))..createSync();
      final replacer = InPlaceReplacer(
        work,
        onStep: (current) {
          if (current != step) return;
          for (final file in [
            ...work.listSync().whereType<File>(),
            if (File(source).existsSync()) File(source),
            if (File(target).existsSync()) File(target),
          ]) {
            file.copySync(p.join(frozen.path, p.basename(file.path)));
          }
        },
      );
      replace(replacer);

      File(target).deleteSync();
      work.createSync();
      for (final file in frozen.listSync().whereType<File>()) {
        final name = p.basename(file.path);
        final isMedia = name.startsWith("a.");
        file.copySync(p.join(isMedia ? root.path : work.path, name));
      }
      if (step == 2) {
        // Killed in the middle of the write.
        File(source).writeAsBytesSync(converted.sublist(0, 1000));
      }

      expect(InPlaceReplacer(work).recoverSync(), source);
      expectOriginal();
      expect(work.listSync(), isEmpty);
      expect(InPlaceReplacer(work).recoverSync(), isNull);
    });
  }

  test("does not touch a file that changed after it was read", () {
    final stamp = SourceStamp.ofSync(source);
    File(source).writeAsBytesSync([1, 2, 3]);
    expect(
      () => InPlaceReplacer(work).replaceSync(
        source: source,
        target: target,
        newContent: newContent,
        stamp: stamp,
      ),
      throwsA(isA<ReplaceException>()),
    );
    expect(File(source).readAsBytesSync(), [1, 2, 3]);
  });

  test("never writes over another file", () {
    File(target).writeAsStringSync("another photo");
    expect(
      () => replace(InPlaceReplacer(work)),
      throwsA(isA<ReplaceException>()),
    );
    expect(File(target).readAsStringSync(), "another photo");
    expect(File(source).readAsBytesSync(), original);
    expect(freeTargetSync(source, ".jpg"), p.join(root.path, "a (1).jpg"));
  });

  test("does not start when an earlier replacement is open", () {
    work.createSync();
    File(p.join(work.path, "journal.json")).writeAsStringSync("{}");
    expect(
      () => replace(InPlaceReplacer(work)),
      throwsA(isA<ReplaceException>()),
    );
    expectOriginal();
  });
}
