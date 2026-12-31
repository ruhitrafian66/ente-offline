// Offline fork: "Convert to JPG and MP4" tool page. There is no review of
// single files: the owner wants all files of the other formats converted.
//
// Offline fork: not localized. The new user-facing strings in this file are
// hardcoded English.

import "dart:async";

import "package:ente_components/ente_components.dart";
import "package:ente_pure_utils/ente_pure_utils.dart";
import "package:ente_strings/ente_strings.dart";
import "package:flutter/material.dart";
import "package:logging/logging.dart";
import "package:path/path.dart" as p;
import "package:permission_handler/permission_handler.dart";
import "package:photos/services/format_convert/format_converter.dart";
import "package:photos/services/format_convert_service.dart";
import "package:photos/ui/settings/file_access_section.dart";
import "package:wakelock_plus/wakelock_plus.dart";

enum _Stage { scanning, noAccess, ready, running, done }

class FormatConvertPage extends StatefulWidget {
  const FormatConvertPage({super.key});

  @override
  State<FormatConvertPage> createState() => _FormatConvertPageState();
}

class _FormatConvertPageState extends State<FormatConvertPage> {
  static const _maxListedProblems = 30;

  final _logger = Logger("FormatConvertPage");

  _Stage _stage = _Stage.scanning;
  List<ConvertItem> _items = [];
  Object? _scanError;
  int _scanDone = 0;
  int _scanTotal = 0;
  bool _dropExtraData = false;

  int _runDone = 0;
  int _runTotal = 0;
  String _currentName = "";
  bool _cancelRequested = false;
  List<ConvertResult> _results = [];

  @override
  void initState() {
    super.initState();
    unawaited(_scan());
  }

  Future<void> _scan() async {
    setState(() {
      _stage = _Stage.scanning;
      _scanError = null;
      _scanDone = 0;
      _scanTotal = 0;
      _items = [];
    });
    try {
      if (!await hasAllFilesAccess()) {
        if (mounted) setState(() => _stage = _Stage.noAccess);
        return;
      }
      final items = await FormatConvertService.instance.scan(
        onProgress: (done, total) {
          if (!mounted) return;
          setState(() {
            _scanDone = done;
            _scanTotal = total;
          });
        },
      );
      if (!mounted) return;
      setState(() {
        _items = items;
        _stage = _Stage.ready;
      });
    } catch (e, s) {
      _logger.severe("Format scan failed", e, s);
      if (!mounted) return;
      setState(() {
        _scanError = e;
        _stage = _Stage.ready;
      });
    }
  }

  Future<void> _requestAccess() async {
    await Permission.manageExternalStorage.request();
    if (mounted) await _scan();
  }

  List<ConvertItem> get _convertible => _items
      .where((item) => item.skipFor(dropExtraData: _dropExtraData) == null)
      .toList();

  Future<void> _confirmAndRun() async {
    final items = _convertible;
    if (items.isEmpty) return;
    final confirmed = await showBottomSheetComponent<bool>(
      context: context,
      builder: (sheetContext) => BottomSheetComponent(
        title: "Convert ${_files(items.length)}?",
        message:
            "Each new file takes the place of its original. The originals "
            "do not go to the trash, and you cannot get them back.\n\n"
            "The app checks each new file before it replaces the original. "
            "HEIF photos become much larger as JPG, so the photos can use "
            "more storage than before."
            "${_dropExtraData ? "\n\nThe HDR, depth and motion data of "
                      "photos is lost." : ""}",
        illustration: Image.asset("assets/warning-red.png"),
        closeTooltip: sheetContext.strings.close,
        actions: [
          ButtonComponent(
            label: "Convert and replace originals",
            variant: ButtonComponentVariant.critical,
            shouldSurfaceExecutionStates: false,
            onTap: () => Navigator.of(sheetContext).pop(true),
          ),
          ButtonComponent(
            label: sheetContext.strings.cancel,
            variant: ButtonComponentVariant.secondary,
            shouldSurfaceExecutionStates: false,
            onTap: () => Navigator.of(sheetContext).pop(false),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _run(items);
  }

  Future<void> _run(List<ConvertItem> items) async {
    setState(() {
      _stage = _Stage.running;
      _runDone = 0;
      _runTotal = items.length;
      _currentName = "";
      _cancelRequested = false;
      _results = [];
    });
    unawaited(WakelockPlus.enable());
    var results = <ConvertResult>[];
    try {
      results = await FormatConvertService.instance.run(
        items,
        dropExtraData: _dropExtraData,
        isCancelled: () => _cancelRequested || !mounted,
        onProgress: (done, current) {
          if (!mounted) return;
          setState(() {
            _runDone = done;
            _currentName = p.basename(current.source.path);
          });
        },
      );
    } catch (e, s) {
      _logger.severe("Format conversion run failed", e, s);
    } finally {
      unawaited(WakelockPlus.disable());
    }
    if (!mounted) return;
    setState(() {
      _results = results;
      _stage = _Stage.done;
    });
  }

  void _requestCancel() => setState(() => _cancelRequested = true);

  String _files(int count) => count == 1 ? "1 file" : "$count files";

  @override
  Widget build(BuildContext context) {
    final colors = context.componentColors;
    final isRunning = _stage == _Stage.running;
    return PopScope(
      canPop: !isRunning,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && isRunning) _requestCancel();
      },
      child: Scaffold(
        backgroundColor: colors.backgroundBase,
        body: AppBarComponent(
          title: "Convert to JPG and MP4",
          backgroundColor: colors.backgroundBase,
          slivers: [
            switch (_stage) {
              _Stage.scanning => _centered(_buildScanning()),
              _Stage.noAccess => _centered(_buildNoAccess()),
              _Stage.ready when _items.isEmpty => _centered(_buildNothing()),
              _Stage.ready => _list(_buildReady()),
              _Stage.running => _centered(_buildRunning()),
              _Stage.done => _list(_buildDone()),
            },
          ],
        ),
        bottomNavigationBar: _buildBottomBar(),
      ),
    );
  }

  Widget _centered(List<Widget> children) => SliverFillRemaining(
    hasScrollBody: false,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(Spacing.xxl, 0, Spacing.xxl, 48),
      child: Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: children),
      ),
    ),
  );

  Widget _list(List<Widget> children) => SliverPadding(
    padding: const EdgeInsets.fromLTRB(
      Spacing.lg,
      Spacing.sm,
      Spacing.lg,
      Spacing.xxl,
    ),
    sliver: SliverList.list(children: children),
  );

  Widget _note(String text, {TextAlign? align}) => Text(
    text,
    style: TextStyles.mini.copyWith(color: context.componentColors.textLight),
    textAlign: align,
  );

  Widget _heading(String text) => Padding(
    padding: const EdgeInsets.only(top: Spacing.lg, bottom: Spacing.xs),
    child: Text(
      text,
      style: TextStyles.bodyBold.copyWith(
        color: context.componentColors.textBase,
      ),
    ),
  );

  Widget _line(String label, String value, {Color? color}) {
    final style = TextStyles.body.copyWith(
      color: color ?? context.componentColors.textBase,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
      child: Row(
        children: [
          Expanded(child: Text(label, style: style)),
          const SizedBox(width: Spacing.md),
          Text(value, style: style),
        ],
      ),
    );
  }

  /// One line for each group, the largest group first.
  List<Widget> _countLines<T>(
    Iterable<T> values,
    String Function(T value) label,
  ) {
    final counts = <String, int>{};
    for (final value in values) {
      counts.update(label(value), (count) => count + 1, ifAbsent: () => 1);
    }
    final entries = counts.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return [for (final entry in entries) _line(entry.key, "${entry.value}")];
  }

  String _change(ConvertItem item) {
    final target = item.source.isVideo ? "MP4" : "JPG";
    return item.isRenameOnly
        ? "$target with a wrong name"
        : "${item.format} to $target";
  }

  List<Widget> _buildScanning() => [
    const LoadingComponent(size: LoadingComponentSize.large),
    const SizedBox(height: Spacing.lg),
    _note(
      _scanTotal == 0
          ? "Looking for files…"
          : "Checked $_scanDone of $_scanTotal files",
      align: TextAlign.center,
    ),
  ];

  List<Widget> _buildNoAccess() => [
    Text(
      "All files access is necessary",
      style: TextStyles.large.copyWith(color: context.componentColors.textBase),
      textAlign: TextAlign.center,
    ),
    const SizedBox(height: Spacing.sm),
    _note(
      "The app replaces files in all folders. Android permits this only with "
      "“All files access”.",
      align: TextAlign.center,
    ),
  ];

  List<Widget> _buildNothing() => [
    Text(
      _scanError == null
          ? "All images are JPG and all videos are MP4"
          : "The scan failed",
      style: TextStyles.large.copyWith(color: context.componentColors.textBase),
      textAlign: TextAlign.center,
    ),
    if (_scanError != null) ...[
      const SizedBox(height: Spacing.sm),
      _note("$_scanError", align: TextAlign.center),
    ],
  ];

  List<Widget> _buildReady() {
    final colors = context.componentColors;
    final convertible = _convertible;
    final skips = _items
        .map((item) => item.skipFor(dropExtraData: _dropExtraData))
        .nonNulls;
    final withExtraData = _items
        .where((item) => item.skip == null && item.hasExtraData)
        .length;
    final bytes = convertible.fold(0, (sum, item) => sum + item.sizeBytes);
    return [
      Text(
        "${_files(convertible.length)} to convert · ${formatBytes(bytes)}",
        style: TextStyles.h2.copyWith(color: colors.textBase),
      ),
      const SizedBox(height: Spacing.sm),
      ..._countLines(convertible, _change),
      const SizedBox(height: Spacing.sm),
      _note(
        "The size of the picture, the date, the place and the camera data "
        "stay. Images are saved as JPG with no visible difference. Videos "
        "are not encoded again, so they stay exactly the same.",
      ),
      if (withExtraData > 0) ...[
        _heading("Photos with HDR, depth or motion data"),
        Row(
          children: [
            Expanded(
              child: _note(
                "${_files(withExtraData)}. A JPG from this tool has only the "
                "normal picture. Switch on to convert these photos also. "
                "Their extra data is then lost.",
              ),
            ),
            const SizedBox(width: Spacing.md),
            ToggleSwitchComponent(
              selected: _dropExtraData,
              onChanged: (value) => setState(() => _dropExtraData = value),
            ),
          ],
        ),
      ],
      if (skips.isNotEmpty) ...[
        _heading("These files do not change"),
        ..._countLines(skips, (skip) => skip.label),
      ],
    ];
  }

  List<Widget> _buildRunning() {
    final colors = context.componentColors;
    return [
      ClipRRect(
        borderRadius: BorderRadius.circular(Radii.xs),
        child: LinearProgressIndicator(
          value: _runTotal == 0 ? null : _runDone / _runTotal,
          minHeight: 6,
          color: colors.primary,
          backgroundColor: colors.fillLight,
        ),
      ),
      const SizedBox(height: Spacing.lg),
      Text(
        _cancelRequested
            ? "Stopping after this file…"
            : "Converting ${_runDone + 1} of $_runTotal",
        style: TextStyles.bodyBold.copyWith(color: colors.textBase),
        textAlign: TextAlign.center,
      ),
      const SizedBox(height: Spacing.xs),
      _note(_currentName, align: TextAlign.center),
      const SizedBox(height: Spacing.lg),
      _note(
        "Keep the app open. If the app stops, it puts the current original "
        "back at the next start.",
        align: TextAlign.center,
      ),
    ];
  }

  List<Widget> _buildDone() {
    final colors = context.componentColors;
    final changed = _results.where((r) => r.isChanged).toList();
    final failed = _results
        .where((r) => r.status == ConvertStatus.failed)
        .toList();
    final skips = _results.map((r) => r.skip).nonNulls;
    final before = changed.fold(0, (sum, r) => sum + r.item.sizeBytes);
    final after = changed.fold(0, (sum, r) => sum + r.outputBytes);
    final notDone = _runTotal - _results.length;
    return [
      Text(
        "${_files(changed.length)} converted",
        style: TextStyles.h2.copyWith(color: colors.textBase),
      ),
      const SizedBox(height: Spacing.sm),
      ..._countLines(changed, (r) => _change(r.item)),
      if (changed.isNotEmpty)
        _line("Storage", "${formatBytes(before)} → ${formatBytes(after)}"),
      if (notDone > 0) _line("Not done", "$notDone"),
      if (skips.isNotEmpty) ...[
        _heading("Not changed"),
        ..._countLines(skips, (skip) => skip.label),
      ],
      if (failed.isNotEmpty) ...[
        _heading("Failed, original kept: ${failed.length}"),
        for (final result in failed.take(_maxListedProblems))
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: _note("${p.basename(result.path)}: ${result.message}"),
          ),
        if (failed.length > _maxListedProblems)
          _note("and ${failed.length - _maxListedProblems} more"),
      ],
    ];
  }

  Widget? _buildBottomBar() {
    final count = _convertible.length;
    final button = switch (_stage) {
      _Stage.scanning => null,
      _Stage.noAccess => ButtonComponent(
        label: "Give access",
        shouldSurfaceExecutionStates: false,
        onTap: _requestAccess,
      ),
      _Stage.ready when _items.isEmpty => ButtonComponent(
        label: "Scan again",
        variant: ButtonComponentVariant.secondary,
        shouldSurfaceExecutionStates: false,
        onTap: _scan,
      ),
      _Stage.ready => ButtonComponent(
        label: "Convert ${_files(count)}",
        isDisabled: count == 0,
        shouldSurfaceExecutionStates: false,
        onTap: _confirmAndRun,
      ),
      _Stage.running => ButtonComponent(
        label: context.strings.cancel,
        variant: ButtonComponentVariant.secondary,
        isDisabled: _cancelRequested,
        shouldSurfaceExecutionStates: false,
        onTap: _requestCancel,
      ),
      _Stage.done => ButtonComponent(
        label: context.strings.done,
        shouldSurfaceExecutionStates: false,
        onTap: () => Navigator.of(context).pop(),
      ),
    };
    if (button == null) return null;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Spacing.lg,
          vertical: Spacing.sm,
        ),
        child: button,
      ),
    );
  }
}
