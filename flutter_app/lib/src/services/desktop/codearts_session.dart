import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:pointycastle/export.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../util/app_paths.dart';

/// CodeArts Agent 会话存取失败（格式不认识、钥匙串不可用等）。
class CodeArtsSessionException implements Exception {
  const CodeArtsSessionException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// CodeArts Agent 本机登录态：VS Code 的 SecretStorage 落在
/// `<userData>/User/globalStorage/state.vscdb` 的 `ItemTable` 里，
/// 值是 `{"type":"Buffer","data":[…]}`，其中 `data` 是 Electron `safeStorage` 密文。
///
/// 和 Trae / WorkBuddy 的 JSON 登录态文件不同，这里不能整份覆盖：
/// 客户端把会话 JSON 序列化后整体加密，所以只能解出明文 → 替换账号字段 → 重新加密。
class CodeArtsSessionStore {
  CodeArtsSessionStore(this.path, {String? password})
      : safeStorage = CodeArtsSafeStorage(password: password);

  /// `state.vscdb` 路径。
  final String path;

  final CodeArtsSafeStorage safeStorage;

  /// 扩展 `huaweicloud.authentication` 存会话用的键名。
  static const String itemKey =
      'secret://{"extensionId":"huaweicloud.authentication","key":"HuaweiCloudSession"}';

  /// 会话里固定不变的应用 id。
  static const String sessionId = 'huawei-cloud-authentication';

  /// VS Code fork 的用户数据目录名（`product.json` 的 `applicationName`）。
  static const String applicationName = 'codearts-agent';

  /// 可能的会话库路径（只为当前平台解析，按存在性挑一个）。
  static List<String> candidatePaths() {
    final dirs = <String>[];
    if (Platform.isWindows) {
      for (final base in [
        Platform.environment['APPDATA'],
        Platform.environment['LOCALAPPDATA'],
      ]) {
        if (base != null && base.isNotEmpty) dirs.add(p.join(base, applicationName));
      }
    } else if (Platform.isMacOS) {
      dirs.add(p.join(AppPaths.home, 'Library', 'Application Support', applicationName));
    } else {
      final config = Platform.environment['XDG_CONFIG_HOME'];
      dirs.add(p.join(
        config != null && config.isNotEmpty ? config : p.join(AppPaths.home, '.config'),
        applicationName,
      ));
    }
    return [
      for (final dir in dirs) p.join(dir, 'User', 'globalStorage', 'state.vscdb'),
    ];
  }

  /// 当前系统上已存在的会话库；客户端没装 / 没登录过时返回 null。
  static CodeArtsSessionStore? locate({String? password}) {
    for (final candidate in candidatePaths()) {
      if (File(candidate).existsSync()) {
        return CodeArtsSessionStore(candidate, password: password);
      }
    }
    return null;
  }

  /// 读出客户端当前登录的会话（明文 Map）；没有登录态时返回 null。
  Future<Map<String, dynamic>?> readSession() async {
    if (!File(path).existsSync()) return null;
    final raw = await _readValue();
    if (raw == null) return null;
    final plain = await safeStorage.decrypt(raw);
    final decoded = jsonDecode(plain);
    if (decoded is! Map) throw const CodeArtsSessionException('登录态不是合法 JSON');
    return decoded.cast<String, dynamic>();
  }

  /// 写回会话；[session] 是完整明文（一般来自 [mergeSession]）。
  Future<void> writeSession(Map<String, dynamic> session) async {
    final blob = await safeStorage.encrypt(jsonEncode(session));
    final value = jsonEncode({'type': 'Buffer', 'data': blob.toList()});
    final db = await _open();
    try {
      final updated = await db.update(
        'ItemTable',
        {'value': value},
        where: 'key = ?',
        whereArgs: [itemKey],
      );
      if (updated == 0) {
        await db.insert('ItemTable', {'key': itemKey, 'value': value});
      }
    } finally {
      await db.close();
    }
  }

  Future<Uint8List?> _readValue() async {
    final db = await _open();
    try {
      final rows = await db.query(
        'ItemTable',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: [itemKey],
      );
      if (rows.isEmpty) return null;
      final raw = rows.first['value'];
      if (raw == null) return null;
      // 正常是 JSON 字符串；个别版本会把 Buffer JSON 存成 BLOB。
      final text = raw is String ? raw : utf8.decode(raw as List<int>);
      final decoded = jsonDecode(text);
      if (decoded is! Map) return null;
      final data = decoded['data'];
      if (data is! List) return null;
      return Uint8List.fromList([for (final byte in data) (byte as num).toInt()]);
    } on DatabaseException catch (error) {
      throw CodeArtsSessionException('读取客户端登录态失败：${error.toString()}');
    } finally {
      await db.close();
    }
  }

  Future<Database> _open() async {
    sqfliteFfiInit();
    return databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(singleInstance: false),
    );
  }

  /// 用账号库里的 [credential] 覆盖客户端当前会话，保留客户端自己的其余字段。
  ///
  /// 客户端只认「一份」登录态，所以换号必须替换整个会话；但
  /// `safelyRenewTokenInterval` 这类节奏参数属于客户端本地设置，必须原样保留。
  static Map<String, dynamic> mergeSession(
    Map<String, dynamic> live,
    Map<String, dynamic> credential,
  ) {
    for (final field in ['accessKey', 'secretKey', 'securitytoken']) {
      final value = credential[field]?.toString() ?? '';
      if (value.isEmpty) {
        throw const FormatException('账号凭据缺少 AK/SK/STS，请重新登录该账号');
      }
    }
    final next = Map<String, dynamic>.from(live);
    next['id'] = sessionId;

    final account = credential['account'];
    if (account is Map) {
      next['account'] = {
        'id': account['id']?.toString() ?? '',
        'label': account['label']?.toString() ?? '',
      };
    }
    next['scopes'] = credential['scopes'] ?? next['scopes'] ?? const <String>[];
    next['accessToken'] = credential['accessToken']?.toString() ?? next['accessToken'] ?? '';
    for (final field in [
      'accessKey',
      'secretKey',
      'securitytoken',
      'expires_at',
      'domainId',
      'refresh_token',
    ]) {
      final value = credential[field];
      if (value != null) next[field] = value;
    }
    if (credential['loginContext'] is Map) {
      next['loginContext'] = credential['loginContext'];
    }
    // 缺失时用扩展自己的默认值（30 分钟），避免写进一个客户端不认的间隔。
    next['safelyRenewTokenInterval'] = live['safelyRenewTokenInterval'] ?? 1800000;
    return next;
  }
}

/// Electron `safeStorage`（Chromium OSCrypt）在 CodeArts Agent 上的等价实现。
///
/// - Linux：`v11` 前缀 + AES-128-CBC，密钥由系统钥匙串里的
///   `Chromium Safe Storage` 口令经 PBKDF2-SHA1（1 次迭代）派生
/// - macOS：`v10` 前缀，同上但 1003 次迭代
/// - Windows：没有前缀，直接走 DPAPI（`CryptProtectData`，当前用户）
class CodeArtsSafeStorage {
  CodeArtsSafeStorage({String? password}) : _passwordOverride = password;

  /// 测试 / 诊断用：显式指定钥匙串口令，跳过系统查询。
  final String? _passwordOverride;

  static const String _salt = 'saltysalt';

  /// Chromium 拿不到钥匙串时的硬编码口令（Linux / macOS 兜底）。
  static const String _fallbackPassword = 'peanuts';

  /// libsecret 里存口令用的 schema 名，Chromium 硬编码。
  static const String _schemaName = 'chrome_libsecret_os_crypt_password_v2';

  static const String _linuxApplication = CodeArtsSessionStore.applicationName;

  String? _password;
  bool _looked = false;

  static int get _iterations => Platform.isMacOS ? 1003 : 1;

  /// 写回时使用的前缀：与客户端自己写出来的保持一致。
  static String get _version => Platform.isMacOS ? 'v10' : 'v11';

  /// 解密 `state.vscdb` 里的密文。
  Future<String> decrypt(Uint8List blob) async {
    if (Platform.isWindows) {
      return utf8.decode(await _dpapi(blob, protect: false));
    }
    if (blob.length <= 3) throw const CodeArtsSessionException('登录态密文长度异常');
    final version = ascii.decode(blob.sublist(0, 3), allowInvalid: true);
    if (version != 'v10' && version != 'v11') {
      throw CodeArtsSessionException('未知的登录态密文格式：$version');
    }
    final body = blob.sublist(3);
    for (final candidate in await _candidates()) {
      try {
        final plain = _aes(body, candidate, encrypt: false);
        _password = candidate;
        return utf8.decode(plain);
      } catch (_) {
        // 口令不对时 PKCS7 去填充会抛错，换下一个候选。
      }
    }
    throw const CodeArtsSessionException(
      '无法解密 CodeArts 登录态：取不到系统钥匙串口令（Linux 需要 gnome-keyring / KWallet）',
    );
  }

  /// 加密明文，返回与客户端同格式的密文（含版本前缀）。
  Future<Uint8List> encrypt(String plain) async {
    final bytes = Uint8List.fromList(utf8.encode(plain));
    if (Platform.isWindows) return _dpapi(bytes, protect: true);
    final password = _password ?? await _lookupPassword() ?? _fallbackPassword;
    final body = _aes(bytes, password, encrypt: true);
    return Uint8List.fromList([...ascii.encode(_version), ...body]);
  }

  Future<List<String>> _candidates() async {
    final password = await _lookupPassword();
    return [
      if (password != null && password.isNotEmpty) password,
      _fallbackPassword,
    ];
  }

  Future<String?> _lookupPassword() async {
    if (_passwordOverride != null) return _passwordOverride;
    if (_looked) return _password;
    _looked = true;
    _password = await _loadPassword();
    return _password;
  }

  static Future<String?> _loadPassword() async {
    if (Platform.isMacOS) return _macPassword();
    if (Platform.isLinux) return _linuxPassword();
    return null;
  }

  /// Linux：口令在 libsecret 里，`application` 属性是客户端数据目录名。
  static Future<String?> _linuxPassword() async {
    try {
      final tool = await Process.run('secret-tool', [
        'lookup',
        'application',
        _linuxApplication,
        'xdg:schema',
        _schemaName,
      ]);
      if (tool.exitCode == 0) {
        final value = (tool.stdout as String).trim();
        if (value.isNotEmpty) return value;
      }
    } catch (_) {
      // 没装 secret-tool：退回 libsecret FFI。
    }
    return _Libsecret.lookup(_schemaName, {'application': _linuxApplication});
  }

  /// macOS：钥匙串条目名是 `<应用名> Safe Storage`，账号名同应用名。
  static Future<String?> _macPassword() async {
    for (final app in const ['CodeArts Agent', CodeArtsSessionStore.applicationName]) {
      try {
        final result = await Process.run('security', [
          'find-generic-password',
          '-w',
          '-s',
          '$app Safe Storage',
          '-a',
          app,
        ]);
        if (result.exitCode != 0) continue;
        final value = (result.stdout as String).trim();
        if (value.isNotEmpty) return value;
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  /// Windows：OSCrypt 直接用 DPAPI 包一层，没有前缀也没有 Pbkdf2。
  static Future<Uint8List> _dpapi(Uint8List data, {required bool protect}) async {
    final method = protect ? 'Protect' : 'Unprotect';
    final script = 'Add-Type -AssemblyName System.Security; '
        '\$d=[Convert]::FromBase64String("${base64Encode(data)}"); '
        '\$r=[Security.Cryptography.ProtectedData]::$method(\$d,\$null,"CurrentUser"); '
        '[Convert]::ToBase64String(\$r)';
    final result = await Process.run('powershell', [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      script,
    ]);
    final output = (result.stdout as String).trim();
    if (result.exitCode != 0 || output.isEmpty) {
      throw const CodeArtsSessionException('Windows DPAPI 调用失败，无法读写客户端登录态');
    }
    return base64Decode(output);
  }

  static Uint8List _aes(Uint8List input, String password, {required bool encrypt}) {
    final iv = Uint8List(16)..fillRange(0, 16, 0x20);
    final cipher = PaddedBlockCipherImpl(PKCS7Padding(), CBCBlockCipher(AESEngine()))
      ..init(
        encrypt,
        PaddedBlockCipherParameters<ParametersWithIV<KeyParameter>, Null>(
          ParametersWithIV(KeyParameter(_deriveKey(password)), iv),
          null,
        ),
      );
    return cipher.process(input);
  }

  static Uint8List _deriveKey(String password) {
    final derivator = PBKDF2KeyDerivator(HMac(SHA1Digest(), 64))
      ..init(Pbkdf2Parameters(
        Uint8List.fromList(utf8.encode(_salt)),
        _iterations,
        16,
      ));
    return derivator.process(Uint8List.fromList(utf8.encode(password)));
  }
}

// ---------------------------------------------------------------------------
// libsecret（Linux）
// ---------------------------------------------------------------------------

typedef _MallocNative = Pointer<Uint8> Function(IntPtr);
typedef _Malloc = Pointer<Uint8> Function(int);
typedef _FreeNative = Void Function(Pointer<Uint8>);
typedef _Free = void Function(Pointer<Uint8>);
typedef _HashTableNewNative = Pointer<Void> Function(Pointer<Void>, Pointer<Void>);
typedef _HashTableNew = Pointer<Void> Function(Pointer<Void>, Pointer<Void>);
typedef _HashTableInsertNative = Void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>);
typedef _HashTableInsert = void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>);
typedef _HashTableDestroyNative = Void Function(Pointer<Void>);
typedef _HashTableDestroy = void Function(Pointer<Void>);
typedef _ErrorFreeNative = Void Function(Pointer<Void>);
typedef _ErrorFree = void Function(Pointer<Void>);
typedef _LookupNative = Pointer<Uint8> Function(
  Pointer<Uint8>,
  Pointer<Void>,
  Pointer<Void>,
  Pointer<Pointer<Void>>,
);
typedef _Lookup = Pointer<Uint8> Function(
  Pointer<Uint8>,
  Pointer<Void>,
  Pointer<Void>,
  Pointer<Pointer<Void>>,
);
typedef _PasswordFreeNative = Void Function(Pointer<Uint8>);
typedef _PasswordFree = void Function(Pointer<Uint8>);

/// 直接调用 libsecret 取钥匙串口令。
///
/// 系统里不一定有 `secret-tool`（本机就没有），而 Secret Service 的会话绑定在
/// D-Bus 连接上，用 `gdbus` 每次新建连接拿不到上次 `OpenSession` 的会话，
/// 因此这里走 FFI：一次性完成 OpenSession + Lookup。
class _Libsecret {
  _Libsecret._();

  /// SecretSchema 的固定布局：`{ const gchar* name; gint flags;
  ///   SecretSchemaAttribute attributes[32]; }`，属性项是
  /// `{ const gchar* name; gint type; }`（8 字节指针对齐后 16 字节）。
  static const int _schemaSize = 16 + 32 * 16;
  static const int _attributeStride = 16;

  static _Libsecret? _instance;
  static bool _opened = false;

  final DynamicLibrary _secret = DynamicLibrary.open('libsecret-1.so.0');
  final DynamicLibrary _glib = DynamicLibrary.open('libglib-2.0.so.0');

  /// 查不到口令（或系统没有 libsecret）时返回 null。
  static String? lookup(String schema, Map<String, String> attributes) {
    if (!_opened) {
      _opened = true;
      try {
        _instance = _Libsecret._();
      } catch (_) {
        _instance = null;
      }
    }
    try {
      return _instance?._lookup(schema, attributes);
    } catch (_) {
      return null;
    }
  }

  String? _lookup(String schema, Map<String, String> attributes) {
    final malloc = _glib.lookupFunction<_MallocNative, _Malloc>('g_malloc0');
    final free = _glib.lookupFunction<_FreeNative, _Free>('g_free');
    final hashNew = _glib.lookupFunction<_HashTableNewNative, _HashTableNew>('g_hash_table_new');
    final hashInsert =
        _glib.lookupFunction<_HashTableInsertNative, _HashTableInsert>('g_hash_table_insert');
    final hashDestroy =
        _glib.lookupFunction<_HashTableDestroyNative, _HashTableDestroy>('g_hash_table_destroy');
    final errorFree = _glib.lookupFunction<_ErrorFreeNative, _ErrorFree>('g_error_free');
    final strHash = _glib.lookup<NativeFunction<Uint32 Function(Pointer<Void>)>>('g_str_hash');
    final strEqual = _glib
        .lookup<NativeFunction<Int32 Function(Pointer<Void>, Pointer<Void>)>>('g_str_equal');
    final lookupv = _secret.lookupFunction<_LookupNative, _Lookup>('secret_password_lookupv_sync');
    final passwordFree =
        _secret.lookupFunction<_PasswordFreeNative, _PasswordFree>('secret_password_free');

    final owned = <Pointer<Uint8>>[];
    Pointer<Void> table = nullptr;
    Pointer<Pointer<Void>> errorOut = nullptr;
    try {
      // 字符串都从 glib 堆分配（g_malloc0 会补 0，天然满足 C 字符串结尾与
      // attributes 数组以 NULL name 结束的要求）。
      Pointer<Uint8> alloc(String value) {
        final bytes = utf8.encode(value);
        final ptr = malloc(bytes.length + 1);
        ptr.asTypedList(bytes.length + 1).setAll(0, bytes);
        owned.add(ptr);
        return ptr;
      }

      final schemaPtr = malloc(_schemaSize);
      owned.add(schemaPtr);
      schemaPtr.cast<Pointer<Uint8>>()[0] = alloc(schema);
      schemaPtr.cast<Int32>()[2] = 0; // flags = SECRET_SCHEMA_NONE

      var index = 0;
      for (final entry in attributes.entries) {
        if (index >= 31) break;
        final slot = schemaPtr.elementAt(16 + index * _attributeStride);
        slot.cast<Pointer<Uint8>>()[0] = alloc(entry.key);
        slot.cast<Int32>()[2] = 0; // SECRET_SCHEMA_ATTRIBUTE_STRING
        index++;
      }

      table = hashNew(
        Pointer<Void>.fromAddress(strHash.address),
        Pointer<Void>.fromAddress(strEqual.address),
      );
      for (final entry in attributes.entries) {
        final key = alloc(entry.key);
        final value = alloc(entry.value);
        hashInsert(table, Pointer<Void>.fromAddress(key.address), Pointer<Void>.fromAddress(value.address));
      }
      errorOut = malloc(8).cast<Pointer<Void>>();

      final passwordPtr = lookupv(schemaPtr, table, nullptr, errorOut);
      if (errorOut.value != nullptr) {
        errorFree(errorOut.value);
        return null;
      }
      if (passwordPtr == nullptr) return null;
      try {
        final units = <int>[];
        var offset = 0;
        while (true) {
          final byte = passwordPtr.cast<Uint8>()[offset];
          if (byte == 0) break;
          units.add(byte);
          offset++;
        }
        return utf8.decode(units);
      } finally {
        passwordFree(passwordPtr);
      }
    } finally {
      if (errorOut != nullptr) free(errorOut.cast<Uint8>());
      if (table != nullptr) hashDestroy(table);
      for (final ptr in owned) {
        free(ptr);
      }
    }
  }
}
