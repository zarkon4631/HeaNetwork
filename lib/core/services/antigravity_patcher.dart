import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../platform/windows/win32.dart' as win32;

final _originalField = ascii.encode('ineligible');
final _patchedField = ascii.encode('inexigible');
const _chunkSize = 1024 * 1024; // 1 MiB streaming buffer (binaries are ~200 MB)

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
    Future<void> Function(String? executable)? stopAstraProcesses,
    Future<bool> Function(
      String executable,
      List<String> arguments,
      Map<String, String> environment,
    )? startProcess,
  })  : _environment = environment ?? Platform.environment,
        _runningExecutables = runningExecutables ?? _defaultRunningExecutables,
        _stopProcesses = stopProcesses ?? _defaultStopProcesses,
        _stopAstraProcesses = stopAstraProcesses ?? _defaultStopAstraProcesses,
        _startProcess = startProcess ?? _defaultStartProcess;

  final Map<String, String> _environment;
  final List<String> Function() _runningExecutables;
  final Future<void> Function() _stopProcesses;
  final Future<void> Function(String? executable) _stopAstraProcesses;
  final Future<bool> Function(
    String executable,
    List<String> arguments,
    Map<String, String> environment,
  ) _startProcess;

  static List<String> proxyArguments(int port) => [
        '--proxy-server=http://127.0.0.1:$port',
        '--proxy-bypass-list=localhost;127.0.0.1;[::1];<local>',
      ];

  static Map<String, String> proxyEnvironment(
    int port, [
    Map<String, String> base = const {},
  ]) {
    final url = 'http://127.0.0.1:$port';
    return {
      ...base,
      'HTTP_PROXY': url,
      'HTTPS_PROXY': url,
      'http_proxy': url,
      'https_proxy': url,
      'NO_PROXY': 'localhost,127.0.0.1,::1',
      'no_proxy': 'localhost,127.0.0.1,::1',
    };
  }

  /// Process-only proxy environment for Astra (`Astra.exe` reqwest + WebView2 UI).
  static Map<String, String> astraProxyEnvironment(
    int port, [
    Map<String, String> base = const {},
  ]) {
    final url = 'http://127.0.0.1:$port';
    final webviewArgs = proxyArguments(port).join(' ');
    final existing =
        (base['WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS'] ?? '').trim();
    return {
      ...proxyEnvironment(port, base),
      'ALL_PROXY': url,
      'all_proxy': url,
      'WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS': existing.isEmpty
          ? webviewArgs
          : '$existing $webviewArgs',
    };
  }

  static bool _isAstraExecutableName(String lowerName) =>
      lowerName == 'astra.exe' ||
      lowerName == 'astraui.exe' ||
      (lowerName.startsWith('astra-') && lowerName.endsWith('.exe'));

  bool isAstraRunning() {
    final sep = Platform.pathSeparator;
    for (final executable in _runningExecutables()) {
      final name = executable
          .replaceAll('/', sep)
          .split(sep)
          .last
          .toLowerCase();
      if (_isAstraExecutableName(name)) return true;
    }
    return false;
  }

  String? findAstraExecutable({Iterable<String> installRoots = const []}) {
    final sep = Platform.pathSeparator;
    for (final executable in _runningExecutables()) {
      final name = executable
          .replaceAll('/', sep)
          .split(sep)
          .last
          .toLowerCase();
      if (name == 'astra.exe' && File(executable).existsSync()) {
        return executable;
      }
      if (_isAstraExecutableName(name)) {
        final sibling = File('${File(executable).parent.path}${sep}Astra.exe');
        if (sibling.existsSync()) return sibling.path;
      }
    }
    final roots = <String>[
      ...installRoots,
      ..._knownAstraInstallRoots(),
    ];
    for (final root in roots) {
      if (root.isEmpty) continue;
      final file = File('$root${sep}Astra.exe');
      if (file.existsSync()) return file.path;
    }
    return null;
  }

  /// Launches Astra with process-only `HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY`
  /// and WebView2 `--proxy-server` arguments pointing at `127.0.0.1:[port]`.
  /// Returns false when `Astra.exe` cannot be found.
  Future<bool> launchAstraWithProxy(
    int port, {
    bool restartIfRunning = true,
    Iterable<String> installRoots = const [],
  }) async {
    final exe = findAstraExecutable(installRoots: installRoots);
    if (exe == null) return false;
    if (restartIfRunning && isAstraRunning()) {
      await _stopAstraProcesses(exe);
    }
    return _startProcess(
      exe,
      const [],
      astraProxyEnvironment(port, _environment),
    );
  }

  bool isAppRunning() {
    final sep = Platform.pathSeparator;
    for (final executable in _runningExecutables()) {
      final name = executable
          .replaceAll('/', sep)
          .split(sep)
          .last
          .toLowerCase();
      if (name == 'antigravity.exe' ||
          name == 'antigravity ide.exe' ||
          (name.startsWith('language_server') && name.endsWith('.exe'))) {
        return true;
      }
    }
    return false;
  }

  String? findAppExecutable({Iterable<String> installRoots = const []}) {
    final sep = Platform.pathSeparator;
    for (final executable in _runningExecutables()) {
      final name = executable
          .replaceAll('/', sep)
          .split(sep)
          .last
          .toLowerCase();
      if ((name == 'antigravity.exe' || name == 'antigravity ide.exe') &&
          File(executable).existsSync()) {
        return executable;
      }
    }
    final roots = <String>[
      ...installRoots,
      ..._knownInstallRoots(),
    ];
    for (final root in roots) {
      if (root.isEmpty) continue;
      for (final exe in const ['Antigravity.exe', 'Antigravity IDE.exe']) {
        final file = File('$root$sep$exe');
        if (file.existsSync()) return file.path;
      }
    }
    return null;
  }

  /// Launches Antigravity with Chromium `--proxy-server` flags and process-only
  /// `HTTP_PROXY`/`HTTPS_PROXY` variables pointing at `127.0.0.1:[port]`.
  /// Returns false when `Antigravity.exe` cannot be found.
  Future<bool> launchWithProxy(
    int port, {
    bool restartIfRunning = true,
    Iterable<String> installRoots = const [],
  }) async {
    final exe = findAppExecutable(installRoots: installRoots);
    if (exe == null) return false;
    if (restartIfRunning && isAppRunning()) {
      await _stopProcesses();
    }
    return _startProcess(
      exe,
      proxyArguments(port),
      proxyEnvironment(port, _environment),
    );
  }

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
        final report = await _patchFile(file, from: from, to: to, targetState: targetState);
        if (report.changed) changed++;
        files.add(report.binary);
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
        files.add(await _inspectFile(file));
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

  Future<AntigravityBinaryReport> _inspectFile(File file) async {
    final overlap = _originalField.length - 1;
    var original = 0;
    var patched = 0;
    final tail = <int>[];
    final raf = await file.open();
    try {
      final len = await raf.length();
      if (len < _originalField.length) {
        return _reportCounts(file.path, original: 0, patched: 0);
      }
      final buf = Uint8List(len < _chunkSize ? len : _chunkSize);
      while (true) {
        final n = await raf.readInto(buf);
        if (n == 0) break;
        final List<int> window;
        if (tail.isEmpty) {
          window = Uint8List.sublistView(buf, 0, n);
        } else {
          final merged = Uint8List(tail.length + n);
          merged.setAll(0, tail);
          merged.setRange(tail.length, tail.length + n, buf);
          window = merged;
        }
        // Only count matches that start at or after [tail.length - overlap]
        // (i.e. not already counted entirely inside the previous chunk).
        final limit = window.length - _originalField.length;
        for (var i = 0; i <= limit; i++) {
          if (_matchesAt(window, i, _originalField)) {
            original++;
          } else if (_matchesAt(window, i, _patchedField)) {
            patched++;
          }
        }
        tail.clear();
        if (overlap > 0 && window.length >= overlap) {
          tail.addAll(window.sublist(window.length - overlap));
        } else if (overlap > 0) {
          tail.addAll(window);
        }
      }
    } finally {
      await raf.close();
    }
    return _reportCounts(file.path, original: original, patched: patched);
  }

  Future<({AntigravityBinaryReport binary, bool changed})> _patchFile(
    File file, {
    required List<int> from,
    required List<int> to,
    required AntigravityBinaryState targetState,
  }) async {
    final temp = File(
      '${file.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.heanetwork.tmp',
    );
    final overlap = from.length - 1;
    var replacements = 0;
    var original = 0;
    var patched = 0;
    final raf = await file.open();
    RandomAccessFile? out;
    try {
      final len = await raf.length();
      out = await temp.open(mode: FileMode.write);
      final buf = Uint8List(len == 0 ? 1 : (len < _chunkSize ? len : _chunkSize));
      var carry = Uint8List(0);
      while (true) {
        final n = await raf.readInto(buf);
        if (n == 0) break;
        final work = Uint8List(carry.length + n);
        if (carry.isNotEmpty) work.setAll(0, carry);
        work.setRange(carry.length, carry.length + n, buf);

        // Process up to the safe prefix so a match spanning the boundary stays
        // in [carry] for the next chunk.
        final safeEnd = work.length > overlap ? work.length - overlap : 0;
        var i = 0;
        while (i < safeEnd) {
          if (i + from.length <= work.length && _matchesAt(work, i, from)) {
            for (var j = 0; j < to.length; j++) {
              work[i + j] = to[j];
            }
            replacements++;
            i += from.length;
            continue;
          }
          if (i + _originalField.length <= work.length) {
            if (_matchesAt(work, i, _originalField)) {
              original++;
            } else if (_matchesAt(work, i, _patchedField)) {
              patched++;
            }
          }
          i++;
        }
        // Keep everything from [i] onward as carry (at most [overlap] bytes
        // unless a match extended past [safeEnd], in which case flush up to [i]).
        final flushLen = i;
        if (flushLen > 0) {
          await out.writeFrom(work, 0, flushLen);
        }
        carry = flushLen < work.length
            ? Uint8List.fromList(Uint8List.sublistView(work, flushLen))
            : Uint8List(0);
      }
      if (carry.isNotEmpty) {
        var i = 0;
        while (i < carry.length) {
          if (i + from.length <= carry.length && _matchesAt(carry, i, from)) {
            for (var j = 0; j < to.length; j++) {
              carry[i + j] = to[j];
            }
            replacements++;
            i += from.length;
            continue;
          }
          if (i + _originalField.length <= carry.length) {
            if (_matchesAt(carry, i, _originalField)) {
              original++;
            } else if (_matchesAt(carry, i, _patchedField)) {
              patched++;
            }
          }
          i++;
        }
        await out.writeFrom(carry);
      }
      await out.flush();
      await out.close();
      out = null;
      await raf.close();

      if (replacements == 0) {
        if (await temp.exists()) await temp.delete();
        return (
          binary: _reportCounts(file.path, original: original, patched: patched),
          changed: false,
        );
      }
      await _replaceAtomic(temp, file);
      return (
        binary: AntigravityBinaryReport(
          path: file.path,
          state: targetState,
          occurrences: replacements,
        ),
        changed: true,
      );
    } catch (_) {
      try {
        await out?.close();
      } on Object {
        // Ignore cleanup failure.
      }
      try {
        await raf.close();
      } on Object {
        // Already closed.
      }
      if (await temp.exists()) await temp.delete();
      rethrow;
    }
  }

  AntigravityBinaryReport _reportCounts(
    String path, {
    required int original,
    required int patched,
  }) {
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

    for (final root in _knownInstallRoots()) {
      addRoot(root);
    }
    final home = _environment['USERPROFILE'] ?? '';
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

  List<String> _knownInstallRoots() {
    final sep = Platform.pathSeparator;
    final local = _environment['LOCALAPPDATA'] ?? '';
    final roots = <String>[];
    for (final base in [
      _environment['PROGRAMFILES'] ?? '',
      _environment['PROGRAMFILES(X86)'] ?? '',
    ]) {
      if (base.isEmpty) continue;
      roots.add('$base${sep}Antigravity');
      roots.add('$base${sep}Antigravity IDE');
    }
    if (local.isNotEmpty) {
      roots.addAll([
        '$local${sep}Programs${sep}Antigravity',
        '$local${sep}Programs${sep}Antigravity IDE',
        '$local${sep}Antigravity',
        '$local${sep}Antigravity IDE',
        '$local${sep}agy${sep}bin',
        '$local${sep}agy',
      ]);
    }
    return roots;
  }

  List<String> _knownAstraInstallRoots() {
    final sep = Platform.pathSeparator;
    final local = _environment['LOCALAPPDATA'] ?? '';
    final roots = <String>[];
    if (local.isNotEmpty) {
      roots.addAll([
        '$local${sep}Programs${sep}Astra',
        '$local${sep}Astra',
      ]);
    }
    for (final base in [
      _environment['PROGRAMFILES'] ?? '',
      _environment['PROGRAMFILES(X86)'] ?? '',
    ]) {
      if (base.isEmpty) continue;
      roots.add('$base${sep}Astra');
    }
    return roots;
  }

  static List<String> _defaultRunningExecutables() =>
      Platform.isWindows ? win32.runningExecutables() : const [];

  static Future<bool> _defaultStartProcess(
    String executable,
    List<String> arguments,
    Map<String, String> environment,
  ) async {
    await Process.start(
      executable,
      arguments,
      workingDirectory: File(executable).parent.path,
      environment: environment,
      mode: ProcessStartMode.detached,
    );
    return true;
  }

  static Future<void> _defaultStopAstraProcesses(String? executable) async {
    if (!Platform.isWindows) return;
    if (executable != null && File(executable).existsSync()) {
      try {
        await Process.run(executable, const ['--stop'])
            .timeout(const Duration(seconds: 5));
        await Future<void>.delayed(const Duration(milliseconds: 500));
      } on Object {
        // Fall through to taskkill.
      }
    }
    final sep = Platform.pathSeparator;
    final stillRunning = win32.runningExecutables().any((p) {
      final name = p.replaceAll('/', sep).split(sep).last.toLowerCase();
      return _isAstraExecutableName(name);
    });
    if (!stillRunning) return;
    for (final name in const [
      'Astra.exe',
      'astraui.exe',
      'astra-island.exe',
      'astra-avatar-engine.exe',
      'astra-stt-sidecar.exe',
      'astra-sherpa-sidecar.exe',
      'astra-vox-sidecar.exe',
      'astra-indexer.exe',
      'astra-hook.exe',
    ]) {
      await Process.run('taskkill', ['/F', '/IM', name]);
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }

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

  static Future<void> _replaceAtomic(File temp, File file) async {
    try {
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

bool _matchesAt(List<int> data, int offset, List<int> needle) {
  for (var j = 0; j < needle.length; j++) {
    if (data[offset + j] != needle[j]) return false;
  }
  return true;
}
