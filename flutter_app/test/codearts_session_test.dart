import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checkin_hub/src/services/desktop/codearts_session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// 测试用的钥匙串口令（真实环境从系统钥匙串取，测试里直接注入）。
const String _password = 'unit-test-password';

Map<String, dynamic> _liveSession() => {
      'account': {'id': 'old-user', 'label': '旧账号'},
      'scopes': <String>[],
      'accessToken': '',
      'accessKey': 'AK-old',
      'secretKey': 'SK-old',
      'securitytoken': 'STS-old',
      'expires_at': '2026-01-01T00:00:00Z',
      'domainId': 'domain-old',
      'safelyRenewTokenInterval': 3599849,
      'loginContext': {
        'pkcePair': {'codeVerifier': 'v', 'codeChallenge': 'c'},
        'dpopKeyPair': {'privateKeyJwk': {}, 'publicKeyJwk': {}},
      },
      'refresh_token': 'refresh-old',
      'id': 'huawei-cloud-authentication',
    };

Map<String, dynamic> _credential() => {
      'account': {'id': 'new-user', 'label': '新账号'},
      'scopes': <String>[],
      'accessToken': '',
      'accessKey': 'AK-new',
      'secretKey': 'SK-new',
      'securitytoken': 'STS-new',
      'expires_at': '2030-01-01T00:00:00Z',
      'domainId': 'domain-new',
      'loginContext': {
        'pkcePair': {'codeVerifier': 'v2', 'codeChallenge': 'c2'},
        'dpopKeyPair': {'privateKeyJwk': {}, 'publicKeyJwk': {}},
      },
      'refresh_token': 'refresh-new',
    };

/// 建一个只有 ItemTable 的会话库，模拟客户端的 state.vscdb。
Future<String> _prepareDatabase(Directory dir, {Uint8List? value}) async {
  final path = '${dir.path}/state.vscdb';
  sqfliteFfiInit();
  final db = await databaseFactoryFfi.openDatabase(
    path,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  await db.execute('CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB)');
  if (value != null) {
    await db.insert('ItemTable', {
      'key': CodeArtsSessionStore.itemKey,
      'value': jsonEncode({'type': 'Buffer', 'data': value.toList()}),
    });
  }
  await db.close();
  return path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('safeStorage 加解密', () {
    test('密文与客户端同格式，且能原样解回', () async {
      final storage = CodeArtsSafeStorage(password: _password);
      final plain = jsonEncode(_liveSession());

      final blob = await storage.encrypt(plain);

      if (!Platform.isWindows) {
        // Linux 写 v11、macOS 写 v10，与客户端自己产生的前缀一致。
        expect(ascii.decode(blob.sublist(0, 3)), Platform.isMacOS ? 'v10' : 'v11');
      }
      expect(await storage.decrypt(blob), plain);
    });

    test('口令不对时解不开，并给出钥匙串提示', () async {
      final blob = await CodeArtsSafeStorage(password: 'wrong-password').encrypt('{"a":1}');

      await expectLater(
        CodeArtsSafeStorage(password: 'another-password').decrypt(blob),
        throwsA(isA<CodeArtsSessionException>()),
      );
    });

    test('前缀不认识时拒绝解密', () async {
      final blob = Uint8List.fromList([...ascii.encode('v99'), 1, 2, 3, 4]);
      await expectLater(
        CodeArtsSafeStorage(password: _password).decrypt(blob),
        throwsA(isA<CodeArtsSessionException>()),
      );
    });
  });

  group('会话合并', () {
    test('替换账号与凭证，保留客户端的续期间隔与未知字段', () {
      final live = _liveSession()..['workspaceStorageHint'] = 'keep-me';

      final merged = CodeArtsSessionStore.mergeSession(live, _credential());

      expect(merged['account'], {'id': 'new-user', 'label': '新账号'});
      expect(merged['accessKey'], 'AK-new');
      expect(merged['secretKey'], 'SK-new');
      expect(merged['securitytoken'], 'STS-new');
      expect(merged['expires_at'], '2030-01-01T00:00:00Z');
      expect(merged['domainId'], 'domain-new');
      expect(merged['refresh_token'], 'refresh-new');
      expect(merged['id'], CodeArtsSessionStore.sessionId);
      // 客户端自己的续期节奏不能被账号库覆盖。
      expect(merged['safelyRenewTokenInterval'], 3599849);
      expect(merged['workspaceStorageHint'], 'keep-me');
      // 原会话对象不被就地修改。
      expect(live['accessKey'], 'AK-old');
    });

    test('客户端缺少续期间隔时补默认值', () {
      final live = _liveSession()..remove('safelyRenewTokenInterval');

      final merged = CodeArtsSessionStore.mergeSession(live, _credential());

      expect(merged['safelyRenewTokenInterval'], 1800000);
    });

    test('凭证缺少 AK/SK/STS 时拒绝写入', () {
      final credential = _credential()..['secretKey'] = '';

      expect(
        () => CodeArtsSessionStore.mergeSession(_liveSession(), credential),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('state.vscdb 读写', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('codearts-session-'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('没有登录态时返回 null', () async {
      final path = await _prepareDatabase(dir);
      final store = CodeArtsSessionStore(path, password: _password);

      expect(await store.readSession(), isNull);
    });

    test('写入后能读回，且客户端当前账号随之变化', () async {
      final crypto = CodeArtsSafeStorage(password: _password);
      final live = jsonEncode(_liveSession());
      final path = await _prepareDatabase(dir, value: await crypto.encrypt(live));

      final store = CodeArtsSessionStore(path, password: _password);
      final read = await store.readSession();
      expect(read?['account'], {'id': 'old-user', 'label': '旧账号'});

      await store.writeSession(
        CodeArtsSessionStore.mergeSession(read!, _credential()),
      );

      final reread = await CodeArtsSessionStore(path, password: _password).readSession();
      expect(reread?['account'], {'id': 'new-user', 'label': '新账号'});
      expect(reread?['accessKey'], 'AK-new');
      expect(reread?['safelyRenewTokenInterval'], 3599849);
      expect(reread?['refresh_token'], 'refresh-new');
    });

    test('原来的密文确实被替换成新的会话', () async {
      final crypto = CodeArtsSafeStorage(password: _password);
      final path = await _prepareDatabase(
        dir,
        value: await crypto.encrypt(jsonEncode(_liveSession())),
      );
      final store = CodeArtsSessionStore(path, password: _password);

      await store.writeSession(
        CodeArtsSessionStore.mergeSession(_liveSession(), _credential()),
      );

      final db = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      final rows = await db.query('ItemTable', where: 'key = ?', whereArgs: [CodeArtsSessionStore.itemKey]);
      await db.close();
      expect(rows, hasLength(1));
      final decoded = jsonDecode(rows.first['value'] as String) as Map;
      expect(decoded['type'], 'Buffer');
      final plain = await crypto.decrypt(
        Uint8List.fromList([for (final byte in decoded['data'] as List) (byte as num).toInt()]),
      );
      expect(jsonDecode(plain)['account']['id'], 'new-user');
    });
  });
}
