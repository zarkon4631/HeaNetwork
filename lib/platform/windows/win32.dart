// Hand-written bindings for the handful of Win32 calls the app needs.
// Only loaded on Windows; everything here is synchronous and cheap.
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

final _kernel32 = DynamicLibrary.open('kernel32.dll');
final _shell32 = DynamicLibrary.open('shell32.dll');
final _user32 = DynamicLibrary.open('user32.dll');
final _gdi32 = DynamicLibrary.open('gdi32.dll');
final _advapi32 = DynamicLibrary.open('advapi32.dll');
final _crypt32 = DynamicLibrary.open('crypt32.dll');
final _wininet = DynamicLibrary.open('wininet.dll');
final _version = DynamicLibrary.open('version.dll');

// ---- processes -----------------------------------------------------------

final _enumProcesses = _kernel32.lookupFunction<
    Int32 Function(Pointer<Uint32>, Uint32, Pointer<Uint32>),
    int Function(Pointer<Uint32>, int, Pointer<Uint32>)>('K32EnumProcesses');
final _openProcess = _kernel32.lookupFunction<
    IntPtr Function(Uint32, Int32, Uint32),
    int Function(int, int, int)>('OpenProcess');
final _closeHandle = _kernel32
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
final _queryImageName = _kernel32.lookupFunction<
    Int32 Function(IntPtr, Uint32, Pointer<Utf16>, Pointer<Uint32>),
    int Function(int, int, Pointer<Utf16>, Pointer<Uint32>)>(
    'QueryFullProcessImageNameW');

const _processQueryLimitedInformation = 0x1000;

/// Full executable paths of all running processes this user may query,
/// de-duplicated. Protected system processes are silently skipped.
List<String> runningExecutables() {
  return using((arena) {
    var capacity = 2048;
    late Pointer<Uint32> pids;
    late int count;
    final needed = arena<Uint32>();
    while (true) {
      pids = arena<Uint32>(capacity);
      if (_enumProcesses(pids, capacity * 4, needed) == 0) return <String>[];
      count = needed.value ~/ 4;
      if (count < capacity) break;
      capacity *= 2;
    }

    final seen = <String>{};
    final out = <String>[];
    final buf = arena<Uint16>(1024).cast<Utf16>();
    final size = arena<Uint32>();
    for (var i = 0; i < count; i++) {
      final pid = pids[i];
      if (pid == 0) continue;
      final h = _openProcess(_processQueryLimitedInformation, 0, pid);
      if (h == 0) continue;
      size.value = 1024;
      if (_queryImageName(h, 0, buf, size) != 0) {
        final path = buf.toDartString(length: size.value);
        if (seen.add(path.toLowerCase())) out.add(path);
      }
      _closeHandle(h);
    }
    return out;
  });
}

/// Executable path of process [pid], or null if it is gone or inaccessible.
String? processPath(int pid) {
  return using((arena) {
    final h = _openProcess(_processQueryLimitedInformation, 0, pid);
    if (h == 0) return null;
    try {
      final buf = arena<Uint16>(1024).cast<Utf16>();
      final size = arena<Uint32>()..value = 1024;
      if (_queryImageName(h, 0, buf, size) == 0) return null;
      return buf.toDartString(length: size.value);
    } finally {
      _closeHandle(h);
    }
  });
}

// ---- elevation -----------------------------------------------------------

final _isUserAnAdmin = _shell32
    .lookupFunction<Int32 Function(), int Function()>('IsUserAnAdmin');
final _shellExecute = _shell32.lookupFunction<
    IntPtr Function(IntPtr, Pointer<Utf16>, Pointer<Utf16>, Pointer<Utf16>,
        Pointer<Utf16>, Int32),
    int Function(int, Pointer<Utf16>, Pointer<Utf16>, Pointer<Utf16>,
        Pointer<Utf16>, int)>('ShellExecuteW');

bool isElevated() => _isUserAnAdmin() != 0;

/// Runs [file] through the shell with [verb] (`runas` asks for elevation,
/// `open` just launches). Returns false if the user declined or it failed.
bool shellExecute(String file, {String verb = 'open', String args = ''}) {
  return using((arena) {
    final r = _shellExecute(
      0,
      verb.toNativeUtf16(allocator: arena),
      file.toNativeUtf16(allocator: arena),
      args.toNativeUtf16(allocator: arena),
      nullptr,
      1, // SW_SHOWNORMAL
    );
    return r > 32;
  });
}

// ---- registry ------------------------------------------------------------

const hkeyCurrentUser = 0x80000001;
const hkeyLocalMachine = 0x80000002;
const _keyRead = 0x20019;
const _keyWrite = 0x20006;
const _regSz = 1;
const _regDword = 4;

final _regCreateKey = _advapi32.lookupFunction<
    Int32 Function(IntPtr, Pointer<Utf16>, Uint32, Pointer<Utf16>, Uint32,
        Uint32, Pointer<Void>, Pointer<IntPtr>, Pointer<Uint32>),
    int Function(int, Pointer<Utf16>, int, Pointer<Utf16>, int, int,
        Pointer<Void>, Pointer<IntPtr>, Pointer<Uint32>)>('RegCreateKeyExW');
final _regOpenKey = _advapi32.lookupFunction<
    Int32 Function(IntPtr, Pointer<Utf16>, Uint32, Uint32, Pointer<IntPtr>),
    int Function(int, Pointer<Utf16>, int, int, Pointer<IntPtr>)>('RegOpenKeyExW');
final _regSetValue = _advapi32.lookupFunction<
    Int32 Function(IntPtr, Pointer<Utf16>, Uint32, Uint32, Pointer<Uint8>, Uint32),
    int Function(int, Pointer<Utf16>, int, int, Pointer<Uint8>, int)>(
    'RegSetValueExW');
final _regQueryValue = _advapi32.lookupFunction<
    Int32 Function(IntPtr, Pointer<Utf16>, Pointer<Uint32>, Pointer<Uint32>,
        Pointer<Uint8>, Pointer<Uint32>),
    int Function(int, Pointer<Utf16>, Pointer<Uint32>, Pointer<Uint32>,
        Pointer<Uint8>, Pointer<Uint32>)>('RegQueryValueExW');
final _regDeleteValue = _advapi32.lookupFunction<
    Int32 Function(IntPtr, Pointer<Utf16>),
    int Function(int, Pointer<Utf16>)>('RegDeleteValueW');
final _regDeleteKey = _advapi32.lookupFunction<
    Int32 Function(IntPtr, Pointer<Utf16>),
    int Function(int, Pointer<Utf16>)>('RegDeleteKeyW');
final _regCloseKey = _advapi32
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>('RegCloseKey');

/// A value under `HKEY_CURRENT_USER\[path]`. Strings and DWORDs only.
class RegistryValue {
  const RegistryValue(this.path, this.name, {this.hive = hkeyCurrentUser});
  final String path;
  final String name;

  /// The root key; `HKEY_CURRENT_USER` unless stated otherwise.
  final int hive;

  T? _withKey<T>(int access, bool create, T? Function(int key, Arena arena) body) {
    return using((arena) {
      final out = arena<IntPtr>();
      final p = path.toNativeUtf16(allocator: arena);
      final status = create
          ? _regCreateKey(hive, p, 0, nullptr, 0, access, nullptr, out, nullptr)
          : _regOpenKey(hive, p, 0, access, out);
      if (status != 0) return null;
      try {
        return body(out.value, arena);
      } finally {
        _regCloseKey(out.value);
      }
    });
  }

  /// The value as a String or int, or null if it does not exist.
  Object? read() => _withKey(_keyRead, false, (key, arena) {
        final n = name.toNativeUtf16(allocator: arena);
        final type = arena<Uint32>();
        final size = arena<Uint32>();
        if (_regQueryValue(key, n, nullptr, type, nullptr, size) != 0) return null;
        final data = arena<Uint8>(size.value + 2);
        if (_regQueryValue(key, n, nullptr, type, data, size) != 0) return null;
        if (type.value == _regDword) return data.cast<Uint32>().value;
        if (type.value == _regSz || type.value == 2) {
          final chars = size.value ~/ 2;
          final s = data.cast<Utf16>().toDartString(length: chars);
          final nul = s.indexOf('\u0000');
          return nul < 0 ? s : s.substring(0, nul);
        }
        return null;
      });

  String? readString() {
    final v = read();
    return v is String ? v : null;
  }

  int? readInt() {
    final v = read();
    return v is int ? v : null;
  }

  bool writeString(String value) =>
      _withKey(_keyWrite, true, (key, arena) {
        final data = value.toNativeUtf16(allocator: arena);
        return _regSetValue(key, name.toNativeUtf16(allocator: arena), 0,
                _regSz, data.cast(), (value.length + 1) * 2) ==
            0;
      }) ??
      false;

  bool writeInt(int value) =>
      _withKey(_keyWrite, true, (key, arena) {
        final data = arena<Uint32>()..value = value;
        return _regSetValue(key, name.toNativeUtf16(allocator: arena), 0,
                _regDword, data.cast(), 4) ==
            0;
      }) ??
      false;

  /// True when the value is gone afterwards (including "was never there").
  bool delete() =>
      _withKey(_keyWrite, false, (key, arena) {
        final r = _regDeleteValue(key, name.toNativeUtf16(allocator: arena));
        return r == 0 || r == 2; // ERROR_FILE_NOT_FOUND
      }) ??
      true;
}

/// Removes an empty key under HKCU. Used by tests to clean up.
bool deleteRegistryKey(String path) => using(
    (arena) => _regDeleteKey(hkeyCurrentUser, path.toNativeUtf16(allocator: arena)) == 0);

// ---- wininet -------------------------------------------------------------

final _internetSetOption = _wininet.lookupFunction<
    Int32 Function(IntPtr, Uint32, Pointer<Void>, Uint32),
    int Function(int, int, Pointer<Void>, int)>('InternetSetOptionW');

/// Tells running programs to re-read the system proxy settings.
void notifyProxySettingsChanged() {
  _internetSetOption(0, 39, nullptr, 0); // INTERNET_OPTION_SETTINGS_CHANGED
  _internetSetOption(0, 37, nullptr, 0); // INTERNET_OPTION_REFRESH
}

// ---- network -------------------------------------------------------------

final _iphlpapi = DynamicLibrary.open('iphlpapi.dll');
final _getIpForwardTable = _iphlpapi.lookupFunction<
    Uint32 Function(Pointer<Uint8>, Pointer<Uint32>, Int32),
    int Function(Pointer<Uint8>, Pointer<Uint32>, int)>('GetIpForwardTable');
final _getIpAddrTable = _iphlpapi.lookupFunction<
    Uint32 Function(Pointer<Uint8>, Pointer<Uint32>, Int32),
    int Function(Pointer<Uint8>, Pointer<Uint32>, int)>('GetIpAddrTable');
final _getIfEntry = _iphlpapi.lookupFunction<Uint32 Function(Pointer<Uint8>),
    int Function(Pointer<Uint8>)>('GetIfEntry');

/// Reads one of the variable-length IP helper tables, or null on failure.
Pointer<Uint8>? _ipTable(Arena arena,
    int Function(Pointer<Uint8>, Pointer<Uint32>, int) fetch) {
  final size = arena<Uint32>();
  fetch(nullptr, size, 0);
  // The table can grow between asking for its size and reading it.
  for (var attempt = 0; attempt < 3 && size.value > 0; attempt++) {
    final buffer = arena<Uint8>(size.value);
    final status = fetch(buffer, size, 0);
    if (status == 0) return buffer;
    if (status != 122) return null; // ERROR_INSUFFICIENT_BUFFER
  }
  return null;
}

// IF_TYPE_SOFTWARE_LOOPBACK, IF_TYPE_PROP_VIRTUAL (Wintun), IF_TYPE_TUNNEL.
const _virtualInterfaceTypes = {24, 53, 131};

/// IPv4 address of the adapter that carries traffic when no VPN is involved:
/// the one with the best default route among real adapters, skipping the
/// virtual ones VPN clients (this one included) create. A socket bound to
/// this address leaves through that adapter even while a tunnel has taken
/// over the routing table. Null when there is no such adapter.
String? defaultRouteAddress() {
  return using((arena) {
    final routes = _ipTable(arena, _getIpForwardTable);
    final addresses = _ipTable(arena, _getIpAddrTable);
    if (routes == null || addresses == null) return null;

    const routeSize = 56; // sizeof(MIB_IPFORWARDROW), all DWORDs
    const ifRowSize = 860; // sizeof(MIB_IFROW)
    final ifRow = arena<Uint8>(ifRowSize);
    int? best;
    var bestMetric = 0;
    final routeCount = routes.cast<Uint32>().value;
    for (var i = 0; i < routeCount; i++) {
      // dwForwardDest, dwForwardMask, .., dwForwardIfIndex@4, .., dwForwardMetric1@9
      final row = (routes + 4 + i * routeSize).cast<Uint32>();
      if (row[0] != 0 || row[1] != 0) continue; // not a default route
      final index = row[4];
      final metric = row[9];
      if (best != null && metric >= bestMetric) continue;
      // MIB_IFROW: wszName[256], dwIndex@512, dwType@516, .., dwOperStatus@544.
      (ifRow + 512).cast<Uint32>().value = index;
      if (_getIfEntry(ifRow) != 0) continue;
      final type = (ifRow + 516).cast<Uint32>().value;
      final status = (ifRow + 544).cast<Uint32>().value;
      // Below IF_OPER_STATUS_CONNECTED the adapter is not passing traffic.
      if (_virtualInterfaceTypes.contains(type) || status < 4) continue;
      best = index;
      bestMetric = metric;
    }
    if (best == null) return null;

    const addressSize = 24; // sizeof(MIB_IPADDRROW): dwAddr, dwIndex@4, ...
    final addressCount = addresses.cast<Uint32>().value;
    for (var i = 0; i < addressCount; i++) {
      final row = addresses + 4 + i * addressSize;
      if ((row + 4).cast<Uint32>().value != best) continue;
      // dwAddr is in network byte order: the bytes read left to right.
      if (row[0] == 0 || (row[0] == 169 && row[1] == 254)) continue;
      return '${row[0]}.${row[1]}.${row[2]}.${row[3]}';
    }
    return null;
  });
}

// ---- file replacement ----------------------------------------------------

final _moveFileEx = _kernel32.lookupFunction<
    Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32),
    int Function(Pointer<Utf16>, Pointer<Utf16>, int)>('MoveFileExW');
final _getLastError = _kernel32
    .lookupFunction<Uint32 Function(), int Function()>('GetLastError');

/// Atomically replaces [destination] with [source] on the same volume.
bool replaceFile(String source, String destination) => using((arena) {
      final from = source.toNativeUtf16(allocator: arena);
      final to = destination.toNativeUtf16(allocator: arena);
      return _moveFileEx(from, to, 0x1 | 0x8) != 0;
    });

int lastError() => _getLastError();

// ---- file description ----------------------------------------------------

final _verInfoSize = _version.lookupFunction<
    Uint32 Function(Pointer<Utf16>, Pointer<Uint32>),
    int Function(Pointer<Utf16>, Pointer<Uint32>)>('GetFileVersionInfoSizeW');
final _verInfo = _version.lookupFunction<
    Int32 Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>),
    int Function(Pointer<Utf16>, int, int, Pointer<Void>)>('GetFileVersionInfoW');
final _verQuery = _version.lookupFunction<
    Int32 Function(Pointer<Void>, Pointer<Utf16>, Pointer<Pointer<Void>>,
        Pointer<Uint32>),
    int Function(Pointer<Void>, Pointer<Utf16>, Pointer<Pointer<Void>>,
        Pointer<Uint32>)>('VerQueryValueW');

/// The "File description" of an executable (e.g. `Google Chrome`), or null.
String? fileDescription(String path) {
  return using((arena) {
    final p = path.toNativeUtf16(allocator: arena);
    final size = _verInfoSize(p, nullptr);
    if (size == 0) return null;
    final block = arena<Uint8>(size).cast<Void>();
    if (_verInfo(p, 0, size, block) == 0) return null;

    final value = arena<Pointer<Void>>();
    final len = arena<Uint32>();
    if (_verQuery(block, r'\VarFileInfo\Translation'.toNativeUtf16(allocator: arena),
                value, len) ==
            0 ||
        len.value < 4) {
      return null;
    }
    final lang = value.value.cast<Uint16>()[0];
    final codePage = value.value.cast<Uint16>()[1];
    String hex(int v) => v.toRadixString(16).padLeft(4, '0');
    final key = '\\StringFileInfo\\${hex(lang)}${hex(codePage)}\\FileDescription';
    if (_verQuery(block, key.toNativeUtf16(allocator: arena), value, len) == 0 ||
        len.value == 0) {
      return null;
    }
    final s = value.value.cast<Utf16>().toDartString(length: len.value);
    final nul = s.indexOf('\u0000');
    final text = (nul < 0 ? s : s.substring(0, nul)).trim();
    return text.isEmpty ? null : text;
  });
}

// ---- icons ---------------------------------------------------------------

final _shGetFileInfo = _shell32.lookupFunction<
    IntPtr Function(Pointer<Utf16>, Uint32, Pointer<Void>, Uint32, Uint32),
    int Function(Pointer<Utf16>, int, Pointer<Void>, int, int)>('SHGetFileInfoW');
final _getIconInfo = _user32.lookupFunction<
    Int32 Function(IntPtr, Pointer<Void>),
    int Function(int, Pointer<Void>)>('GetIconInfo');
final _destroyIcon = _user32
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>('DestroyIcon');
final _getDC =
    _user32.lookupFunction<IntPtr Function(IntPtr), int Function(int)>('GetDC');
final _releaseDC = _user32.lookupFunction<Int32 Function(IntPtr, IntPtr),
    int Function(int, int)>('ReleaseDC');
final _getObject = _gdi32.lookupFunction<
    Int32 Function(IntPtr, Int32, Pointer<Void>),
    int Function(int, int, Pointer<Void>)>('GetObjectW');
final _getDIBits = _gdi32.lookupFunction<
    Int32 Function(IntPtr, IntPtr, Uint32, Uint32, Pointer<Void>, Pointer<Void>,
        Uint32),
    int Function(int, int, int, int, Pointer<Void>, Pointer<Void>, int)>(
    'GetDIBits');
final _deleteObject = _gdi32
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>('DeleteObject');

class IconPixels {
  IconPixels(this.width, this.height, this.bgra);
  final int width;
  final int height;

  /// Top-down, premultiplied BGRA, ready for `decodeImageFromPixels`.
  final Uint8List bgra;
}

/// The 32x32 shell icon of [path], or null when it has none.
IconPixels? fileIcon(String path) {
  return using((arena) {
    const shFileInfoSize = 696; // sizeof(SHFILEINFOW) on x64/arm64
    final info = arena<Uint8>(shFileInfoSize);
    final ok = _shGetFileInfo(path.toNativeUtf16(allocator: arena), 0,
        info.cast(), shFileInfoSize, 0x100 /* SHGFI_ICON | SHGFI_LARGEICON */);
    final hIcon = info.cast<IntPtr>().value;
    if (ok == 0 || hIcon == 0) return null;

    // ICONINFO: fIcon, xHotspot, yHotspot, pad, hbmMask@16, hbmColor@24.
    final iconInfo = arena<Uint8>(32);
    if (_getIconInfo(hIcon, iconInfo.cast()) == 0) {
      _destroyIcon(hIcon);
      return null;
    }
    final hMask = (iconInfo + 16).cast<IntPtr>().value;
    final hColor = (iconInfo + 24).cast<IntPtr>().value;

    IconPixels? result;
    if (hColor != 0) {
      // BITMAP: bmType, bmWidth@4, bmHeight@8, ...
      final bm = arena<Uint8>(32);
      if (_getObject(hColor, 32, bm.cast()) != 0) {
        final width = (bm + 4).cast<Int32>().value;
        final height = (bm + 8).cast<Int32>().value;
        if (width > 0 && height > 0 && width <= 256 && height <= 256) {
          // BITMAPINFOHEADER, asking for 32-bit top-down RGB.
          final bmi = arena<Uint8>(64);
          final h = bmi.cast<Int32>();
          h[0] = 40;
          h[1] = width;
          h[2] = -height;
          (bmi + 12).cast<Uint16>().value = 1;
          (bmi + 14).cast<Uint16>().value = 32;
          final bytes = width * height * 4;
          final pixels = arena<Uint8>(bytes);
          final dc = _getDC(0);
          final lines =
              _getDIBits(dc, hColor, 0, height, pixels.cast(), bmi.cast(), 0);
          _releaseDC(0, dc);
          if (lines == height) {
            final data = Uint8List.fromList(pixels.asTypedList(bytes));
            _premultiply(data);
            result = IconPixels(width, height, data);
          }
        }
      }
    }
    if (hColor != 0) _deleteObject(hColor);
    if (hMask != 0) _deleteObject(hMask);
    _destroyIcon(hIcon);
    return result;
  });
}

void _premultiply(Uint8List bgra) {
  var anyAlpha = false;
  for (var i = 3; i < bgra.length; i += 4) {
    if (bgra[i] != 0) {
      anyAlpha = true;
      break;
    }
  }
  for (var i = 0; i < bgra.length; i += 4) {
    if (!anyAlpha) {
      // Icons without an alpha channel report zero alpha everywhere.
      bgra[i + 3] = 255;
      continue;
    }
    final a = bgra[i + 3];
    if (a == 255) continue;
    bgra[i] = bgra[i] * a ~/ 255;
    bgra[i + 1] = bgra[i + 1] * a ~/ 255;
    bgra[i + 2] = bgra[i + 2] * a ~/ 255;
  }
}

// ---- DPAPI (per-user secret encryption) ----------------------------------

final class _DataBlob extends Struct {
  @Uint32()
  external int cbData;
  external Pointer<Uint8> pbData;
}

final _localFree = _kernel32
    .lookupFunction<IntPtr Function(Pointer<Void>), int Function(Pointer<Void>)>(
        'LocalFree');

final _cryptProtectData = _crypt32.lookupFunction<
    Int32 Function(Pointer<_DataBlob>, Pointer<Utf16>, Pointer<_DataBlob>,
        Pointer<Void>, Pointer<Void>, Uint32, Pointer<_DataBlob>),
    int Function(Pointer<_DataBlob>, Pointer<Utf16>, Pointer<_DataBlob>,
        Pointer<Void>, Pointer<Void>, int, Pointer<_DataBlob>)>(
    'CryptProtectData');

final _cryptUnprotectData = _crypt32.lookupFunction<
    Int32 Function(Pointer<_DataBlob>, Pointer<Pointer<Utf16>>,
        Pointer<_DataBlob>, Pointer<Void>, Pointer<Void>, Uint32,
        Pointer<_DataBlob>),
    int Function(Pointer<_DataBlob>, Pointer<Pointer<Utf16>>,
        Pointer<_DataBlob>, Pointer<Void>, Pointer<Void>, int,
        Pointer<_DataBlob>)>('CryptUnprotectData');

const _cryptProtectUiForbidden = 0x1;

/// Encrypts [plain] for the current Windows user with DPAPI.
Uint8List? dpapiProtect(Uint8List plain) {
  return using((arena) {
    final inData = arena<Uint8>(plain.isEmpty ? 1 : plain.length);
    if (plain.isNotEmpty) inData.asTypedList(plain.length).setAll(0, plain);
    final inBlob = arena<_DataBlob>()
      ..ref.cbData = plain.length
      ..ref.pbData = inData;
    final outBlob = arena<_DataBlob>();
    if (_cryptProtectData(
            inBlob, nullptr, nullptr, nullptr, nullptr, _cryptProtectUiForbidden, outBlob) ==
        0) {
      return null;
    }
    try {
      return Uint8List.fromList(
          outBlob.ref.pbData.asTypedList(outBlob.ref.cbData));
    } finally {
      if (outBlob.ref.pbData != nullptr) _localFree(outBlob.ref.pbData.cast());
    }
  });
}

/// Decrypts bytes produced by [dpapiProtect] for the current Windows user.
Uint8List? dpapiUnprotect(Uint8List cipher) {
  if (cipher.isEmpty) return null;
  return using((arena) {
    final inData = arena<Uint8>(cipher.length);
    inData.asTypedList(cipher.length).setAll(0, cipher);
    final inBlob = arena<_DataBlob>()
      ..ref.cbData = cipher.length
      ..ref.pbData = inData;
    final outBlob = arena<_DataBlob>();
    if (_cryptUnprotectData(
            inBlob, nullptr, nullptr, nullptr, nullptr, _cryptProtectUiForbidden, outBlob) ==
        0) {
      return null;
    }
    try {
      return Uint8List.fromList(
          outBlob.ref.pbData.asTypedList(outBlob.ref.cbData));
    } finally {
      if (outBlob.ref.pbData != nullptr) _localFree(outBlob.ref.pbData.cast());
    }
  });
}

// ---- file & URI associations (HKCU, no admin required) -------------------

/// Registers the `heanetwork://` URI scheme and `.heassh` file extension for
/// the current user so clicking a bundle or link opens it in this executable.
void registerSshAssociations(String executablePath) {
  final cmd = '"$executablePath" "%1"';
  const RegistryValue(r'Software\Classes\heanetwork', '')
      .writeString('URL:HeaNetwork Protocol');
  const RegistryValue(r'Software\Classes\heanetwork', 'URL Protocol')
      .writeString('');
  const RegistryValue(r'Software\Classes\heanetwork\shell\open\command', '')
      .writeString(cmd);
  const RegistryValue(r'Software\Classes\.heassh', '')
      .writeString('HeaNetwork.SshBundle');
  const RegistryValue(r'Software\Classes\HeaNetwork.SshBundle', '')
      .writeString('HeaNetwork SSH Bundle');
  const RegistryValue(
          r'Software\Classes\HeaNetwork.SshBundle\shell\open\command', '')
      .writeString(cmd);
}
