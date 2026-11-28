import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../platform/windows/win32.dart' as win32;

final _originalField = ascii.encode('ineligible');
final _patchedField = ascii.encode('inexigible');

enum AntigravityBinaryState { original, patched, unsupported, unreadable }

class AntigravityBinaryReport {
  const AntigravityBinaryReport({
    required this.path,
    required this.state,
    this.occurrences = 0,
    this.error,
  });

  final String path;
  final AntigravityBinaryState state;
  final int occurrences;
  final String? error;
}

class AntigravityClientReport {
  const AntigravityClientReport(this.files, {this.changedFiles = 0});

  final List<AntigravityBinaryReport> files;
  final int changedFiles;

  bool get found => files.isNotEmpty;
  bool get hasOriginal =>
      files.any((f) => f.state == AntigravityBinaryState.original);
  bool get hasPatched =>
      files.any((f) => f.state == AntigravityBinaryState.patched);
  bool get isPatched =>
      found && files.every((f) => f.state == AntigravityBinaryState.patched);
  String? get firstError =>
      files.where((f) => f.error != null).map((f) => f.error).firstOrNull;
}

class AntigravityPatcher {
  AntigravityPatcher({
    Map<String, String>? environment,
    List<String> Function()? runningExecutables,
    Future<void> Function()? stopProcesses,
  })  : _environment = environment ?? Platform.environment,
        _runningExecutables = runningExecutables ?? _defaultRunningExecutables,
        _stopProcesses = stopProcesses ?? _defaultStopProcesses;

  final Map<String, String> _environment;
  final List<String> Function() _runningExecutables;
  final Future<void> Function() _stopProcesses;

  Future<AntigravityClientReport> inspect({
    Iterable<String> installRoots = const [],
  }) =>
      _inspectAll(_discover(installRoots));

  Future<AntigravityClientReport> apply({
    bool restore = false,
    Iterable<String> installRoots = const [],
  }) async {
    final targets = _discover(installRoots);
    final before = await _inspectAll(targets);
    final wanted = restore
        ? AntigravityBinaryState.patched
        : AntigravityBinaryState.original;
    if (before.files.any((f) => f.state == wanted)) {
      await _stopProcesses();
    }

    final from = restore ? _patchedField : _originalField;
    final to = restore ? _originalField : _patchedField;
    final targetState = restore
        ? AntigravityBinaryState.original
        : AntigravityBinaryState.patched;
    final files = <AntigravityBinaryReport>[];
    var changed = 0;
    for (final file in targets) {
      try {
        final bytes = await file.readAsBytes();
        final replacements = _replaceAll(bytes, from, to);
        if (replacements == 0) {
          files.add(_reportBytes(file.path, bytes));
          continue;
        }
        await _writeAtomic(file, bytes);
        changed++;
        files.add(
          AntigravityBinaryReport(
            path: file.path,
            state: targetState,
            occurrences: replacements,
          ),
        );
      } on Object catch (e) {
        files.add(
          AntigravityBinaryReport(
            path: file.path,
            state: AntigravityBinaryState.unreadable,
            error: '${file.uri.pathSegments.last}: $e',
          ),
        );
      }
    }
    return AntigravityClientReport(files, changedFiles: changed);
  }

  Future<AntigravityClientReport> _inspectAll(List<File> targets) async {
    final files = <AntigravityBinaryReport>[];
    for (final file in targets) {
      try {
        files.add(_reportBytes(file.path, await file.readAsBytes()));
      } on Object catch (e) {
        files.add(
          AntigravityBinaryReport(
            path: file.path,
            state: AntigravityBinaryState.unreadable,
            error: '${file.uri.pathSegments.last}: $e',
          ),
        );
      }
    }
    return AntigravityClientReport(files);
  }

  AntigravityBinaryReport _reportBytes(String path, List<int> bytes) {
    final original = _count(bytes, _originalField);
    final patched = _count(bytes, _patchedField);
    final state = original > 0
        ? AntigravityBinaryState.original
        : patched > 0
            ? AntigravityBinaryState.patched
            : AntigravityBinaryState.unsupported;
    return AntigravityBinaryReport(
      path: path,
      state: state,
      occurrences:
          state == AntigravityBinaryState.original ? original : patched,
    );
  }

  List<File> _discover(Iterable<String> extraRoots) {
    final targets = <String, File>{};
    final separator = Platform.pathSeparator;

    void addTarget(String path) {
      if (path.isEmpty) return;
      final file = File(path);
      if (!file.existsSync()) return;
      final absolute = file.absolute.path;
      final key = absolute
          .replaceAll('/', separator)
          .replaceAll('\\', separator)
          .toLowerCase();
      targets[key] = file;
    }

    void addLanguageServers(String directory) {
      final dir = Directory(directory);
      if (!dir.existsSync()) return;
      for (final entry in dir.listSync(followLinks: false)) {
        if (entry is! File) continue;
        final name = entry.uri.pathSegments.last.toLowerCase();
        if (name.startsWith('language_server') &&
            name.endsWith('.exe') &&
            !name.endsWith('.tmp')) {
          addTarget(entry.path);
        }
      }
    }

    void addRoot(String root) {
      if (root.isEmpty) return;
      String join(String relative) => '$root$separator$relative';
      addTarget(join('agy.exe'));
      final resourcesBin = join('resources${separator}bin');
      final extensionBin = join(
        'resources${separator}app${separator}extensions${separator}antigravity${separator}bin',
      );
      addTarget('$resourcesBin${separator}language_server.exe');
      addTarget('$extensionBin${separator}language_server_windows_x64.exe');
      addTarget('$extensionBin${separator}language_server.exe');
      addLanguageServers(resourcesBin);
      addLanguageServers(extensionBin);
    }

    final local = _environment['LOCALAPPDATA'] ?? '';
    final home = _environment['USERPROFILE'] ?? '';
    for (final base in [
      _environment['PROGRAMFILES'] ?? '',
      _environment['PROGRAMFILES(X86)'] ?? '',
    ]) {
      if (base.isEmpty) continue;
      addRoot('$base${separator}Antigravity');
      addRoot('$base${separator}Antigravity IDE');
    }
    if (local.isNotEmpty) {
      for (final root in [
        '$local${separator}Programs${separator}Antigravity',
        '$local${separator}Programs${separator}Antigravity IDE',
        '$local${separator}Antigravity',
        '$local${separator}Antigravity IDE',
        '$local${separator}agy${separator}bin',
        '$local${separator}agy',
      ]) {
        addRoot(root);
      }
    }
    if (home.isNotEmpty) {
      addRoot('$home$separator.gemini${separator}bin');
    }
    for (final root in extraRoots) {
      addRoot(root);
    }

    for (final executable in _runningExecutables()) {
      final name = executable
          .replaceAll('/', separator)
          .split(separator)
          .last
          .toLowerCase();
      if (name.startsWith('language_server') && name.endsWith('.exe')) {
        addTarget(executable);
        continue;
      }
      if (!{
        'antigravity.exe',
        'antigravity ide.exe',
        'antigravity cli.exe',
        'agy.exe',
      }.contains(name)) {
        continue;
      }
      final file = File(executable);
      final parent = file.parent.path;
      if (name == 'agy.exe') {
        addTarget(executable);
      } else {
        addRoot(parent);
      }
    }
    return targets.values.toList();
  }

  static List<String> _defaultRunningExecutables() =>
      Platform.isWindows ? win32.runningExecutables() : const [];

  static Future<void> _defaultStopProcesses() async {
    if (!Platform.isWindows) return;
    for (final name in [
      'Antigravity.exe',
      'Antigravity IDE.exe',
      'Antigravity CLI.exe',
      'agy.exe',
      'language_server.exe',
      'language_server_windows_x64.exe',
    ]) {
      await Process.run('taskkill', ['/F', '/IM', name]);
    }
    await Future<void>.delayed(const Duration(seconds: 1));
  }

  static Future<void> _writeAtomic(File file, List<int> bytes) async {
    final temp = File(
      '${file.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.heanetwork.tmp',
    );
    try {
      await temp.writeAsBytes(bytes, flush: true);
      if (Platform.isWindows) {
        if (!win32.replaceFile(temp.path, file.path)) {
          final error = win32.lastError();
          throw FileSystemException(
            'MoveFileExW failed',
            file.path,
            OSError('Win32 error $error', error),
          );
        }
      } else {
        await temp.rename(file.path);
      }
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }
}

int _replaceAll(List<int> data, List<int> from, List<int> to) {
  var count = 0;
  var i = 0;
  while (i <= data.length - from.length) {
    var matches = true;
    for (var j = 0; j < from.length; j++) {
      if (data[i + j] != from[j]) {
        matches = false;
        break;
      }
    }
    if (!matches) {
      i++;
      continue;
    }
    for (var j = 0; j < to.length; j++) {
      data[i + j] = to[j];
    }
    count++;
    i += from.length;
  }
  return count;
}

int _count(List<int> data, List<int> needle) {
  if (data.length < needle.length) return 0;
  var count = 0;
  for (var i = 0; i <= data.length - needle.length; i++) {
    var matches = true;
    for (var j = 0; j < needle.length; j++) {
      if (data[i + j] != needle[j]) {
        matches = false;
        break;
      }
    }
    if (matches) count++;
  }
  return count;
}
