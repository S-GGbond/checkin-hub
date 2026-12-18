import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checkin_hub/src/data/app_database.dart';
import 'package:checkin_hub/src/models/account.dart';
import 'package:checkin_hub/src/services/codearts/codearts_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';

/// CodeArts 线协议测试：签名向量对齐官方 SDK-HMAC-SHA256，签到流程用本地
/// HTTP 服务模拟 snap-access 网关，覆盖「可领取 → 领取成功 → 再次签到已领取」。
void main() {
  group('CodeArts 签名', () {
    test('GET canonical 请求与签名与 Python/官方实现一致', () {
      final url = Uri.parse(
        'https://snap-access.cn-north-4.myhuaweicloud.com/v1/ops/delivery?channel=IDE',
      );
      final signed = CodeArtsSigner.sign(
        method: 'GET',
        url: url,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json',
        },
        body: const [],
        accessKey: 'TESTAK',
        secretKey: 'TESTSK',
        securityToken: 'TESTSTS',
        date: '20260101T000000Z',
      );

      expect(CodeArtsSigner.canonicalUri(url.path), '/v1/ops/delivery/');
      expect(CodeArtsSigner.canonicalQuery(url), 'channel=IDE');
      expect(signed['host'], 'snap-access.cn-north-4.myhuaweicloud.com');
      expect(signed['x-sdk-date'], '20260101T000000Z');
      expect(
        signed['authorization'],
        'SDK-HMAC-SHA256 Access=TESTAK, '
        'SignedHeaders=accept;content-type;host;x-sdk-date;x-security-token, '
        'Signature=55e7616b9409baf9831dc190f329084466ef7eade4a0a536b4ce8542e5d6289d',
      );
    });

    test('POST 请求把 body 与 content-type 一起纳入签名', () {
      final url = Uri.parse(
        'https://snap-access.cn-north-4.myhuaweicloud.com/v1/ops/claim',
      );
      final body = utf8.encode('{"campaignId":34,"channel":"IDE"}');
      final signed = CodeArtsSigner.sign(
        method: 'POST',
        url: url,
        headers: {'content-type': 'application/json'},
        body: body,
        accessKey: 'AK',
        secretKey: 'SK',
        securityToken: 'STS',
        date: '20260101T000000Z',
      );
      expect(
        signed['authorization'],
        contains('SignedHeaders=content-type;host;x-sdk-date;x-security-token'),
      );
      final again = CodeArtsSigner.sign(
        method: 'POST',
        url: url,
        headers: {'content-type': 'application/json'},
        body: utf8.encode('{"campaignId":35,"channel":"IDE"}'),
        accessKey: 'AK',
        secretKey: 'SK',
        securityToken: 'STS',
        date: '20260101T000000Z',
      );
      expect(again['authorization'], isNot(signed['authorization']));
    });
  });

  group('CodeArts DPoP', () {
    test('JWT 头带 P-256 公钥，且 ES256 签名可验证', () {
      final key = CodeArtsDpopKey.generate();
      final jwt = key.signJwt(
        htm: 'POST',
        htu: 'https://sts.cn-north-4.myhuaweicloud.com/v1/oauth2/tokens',
      );
      final parts = jwt.split('.');
      expect(parts, hasLength(3));

      final header =
          jsonDecode(
                utf8.decode(base64Url.decode(base64Url.normalize(parts[0]))),
              )
              as Map;
      expect(header['alg'], 'ES256');
      expect(header['typ'], 'dpop+jwt');
      expect((header['jwk'] as Map)['x'], key.publicJwk['x']);
      expect((header['jwk'] as Map)['crv'], 'P-256');

      final payload =
          jsonDecode(
                utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
              )
              as Map;
      expect(payload['htm'], 'POST');
      expect(
        payload['htu'],
        'https://sts.cn-north-4.myhuaweicloud.com/v1/oauth2/tokens',
      );
      expect(payload['jti'], hasLength(64));

      final curve = ECCurve_prime256v1();
      final publicKey = ECPublicKey(
        curve.curve.createPoint(key.x, key.y),
        curve,
      );
      final verifier = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
        ..init(false, PublicKeyParameter<ECPublicKey>(publicKey));
      final raw = base64Url.decode(base64Url.normalize(parts[2]));
      final signature = ECSignature(
        _bigInt(raw.sublist(0, 32)),
        _bigInt(raw.sublist(32)),
      );
      final signingInput = Uint8List.fromList(
        utf8.encode('${parts[0]}.${parts[1]}'),
      );
      expect(verifier.verifySignature(signingInput, signature), isTrue);

      // 私钥可序列化后重建，续期时仍需同一把密钥。
      final restored = CodeArtsDpopKey.fromJson(key.privateJwk);
      expect(restored.publicJwk, key.publicJwk);
      final other = key.signJwt(
        htm: 'POST',
        htu: 'https://sts.cn-north-4.myhuaweicloud.com/v1/oauth2/tokens',
      );
      expect(other.split('.').first, parts.first);
    });
  });

  group('CodeArts 签到', () {
    late AppDatabase db;
    late _FakeGateway gateway;
    late CodeArtsService service;

    setUp(() async {
      db = await AppDatabase.openInMemory();
      gateway = await _FakeGateway.start();
      service = CodeArtsService(db);
    });

    tearDown(() async {
      await gateway.close();
      await db.close();
    });

    Future<int> addAccount() => db.upsertAccount(
      provider: PlatformKind.codearts,
      externalId: 'user-1',
      displayName: '测试账号',
      endpoint: gateway.endpoint,
      credential: jsonEncode({
        'account': {'id': 'user-1', 'label': '测试账号'},
        'accessKey': 'AK',
        'secretKey': 'SK',
        'securitytoken': 'STS',
        'expires_at': DateTime.now()
            .toUtc()
            .add(const Duration(hours: 12))
            .toIso8601String(),
        'refresh_token': '',
        'loginContext': {},
      }),
    );

    test('可领取时领取并回写已签到', () async {
      final id = await addAccount();
      final row = (await db.getAccountRow(id))!;

      final result = await service.checkin(row);

      expect(result['ok'], isTrue);
      expect(result['action'], 'claim');
      expect(result['message'], contains('50'));

      final claimCall = gateway.calls.firstWhere(
        (call) => call['path'] == '/v1/ops/claim',
      );
      expect(claimCall['method'], 'POST');
      final claimBody = claimCall['body'] as Map<String, dynamic>;
      expect(claimBody['campaignId'], 34);
      expect(claimBody['channel'], 'IDE');
      expect(claimBody['idempotentKey'], startsWith('claim_34_'));

      final delivery = gateway.calls.firstWhere(
        (call) => call['path'] == '/v1/ops/delivery',
      );
      expect(delivery['authorization'], contains('SDK-HMAC-SHA256 Access=AK'));
      expect(delivery['securityToken'], 'STS');

      final saved = (await db.listAccounts()).single;
      expect(saved.checkedInToday, isTrue);
      expect(saved.lastCheckinOk, isTrue);
    });

    test('服务端已领取时不再发领取请求', () async {
      gateway.delivery = _delivery(status: 'CLAIMED', claimable: false);
      final id = await addAccount();
      final row = (await db.getAccountRow(id))!;

      final result = await service.checkin(row);

      expect(result['ok'], isTrue);
      expect(result['action'], 'already');
      expect(
        gateway.calls.where((call) => call['path'] == '/v1/ops/claim'),
        isEmpty,
      );
    });

    test('签到状态按服务端活动解析', () async {
      final id = await addAccount();
      final row = (await db.getAccountRow(id))!;

      final status = await service.status(row);

      expect(status['checked_in'], isFalse);
      expect(status['active'], isTrue);
      expect(status['campaign_id'], 34);
      expect(status['benefit_amount'], 50);

      final usage = status['usage'] as Map;
      expect(usage['creditsTotal'], 4050);
      expect(usage['creditsLeft'], 73.88);

      // 卡片读的是落库的状态，额度必须一起写进 last_status。
      final saved = (await db.listAccounts()).single;
      expect(saved.usage, isNotNull);
      expect(saved.usage!.leftLabel, '73.88');
      expect(saved.usage!.totalLabel, '4050');
      expect(saved.usage!.progress, closeTo(73.88 / 4050, 1e-9));

      final statistics = gateway.calls.firstWhere(
        (call) => call['path'] == '/snap-manager/v1/statistics/plugin',
      );
      expect(statistics['authorization'], contains('SDK-HMAC-SHA256 Access=AK'));
    });

    test('额度接口失败不影响签到，卡片不显示额度', () async {
      gateway.statisticsStatus = 500;
      final id = await addAccount();
      final row = (await db.getAccountRow(id))!;

      final result = await service.checkin(row);

      expect(result['ok'], isTrue);
      expect(result['action'], 'claim');
      expect((result['status'] as Map).containsKey('usage'), isFalse);

      final saved = (await db.listAccounts()).single;
      expect(saved.checkedInToday, isTrue);
      expect(saved.usage, isNull);
    });
  });

  test('登录地址使用 PKCE 与回环回调', () async {
    final db = await AppDatabase.openInMemory();
    final service = CodeArtsService(db);
    final session = await service.startLogin(
      timeout: const Duration(milliseconds: 300),
    );
    expect(session.provider, PlatformKind.codearts);

    final url = Uri.parse(session.authUrl);
    expect(url.host, 'codearts.huaweicloud.com');
    expect(url.path, '/portal/authorize');
    expect(url.queryParameters['client_id'], 'codearts-agent');
    expect(url.queryParameters['code_challenge_method'], 'SHA-256');
    expect(url.queryParameters['code_challenge'], hasLength(43));
    expect(url.queryParameters['plugin-name'], 'snap_AIIDE');
    expect(int.parse(url.queryParameters['port']!), greaterThan(0));

    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(session.status.name, 'failed');
    await db.close();
  });

  test('真实网关读取签到状态', () async {
    final path = Platform.environment['CODEARTS_CREDENTIAL_FILE'] ?? '';
    if (path.isEmpty) {
      markTestSkipped('未设置 CODEARTS_CREDENTIAL_FILE，跳过真实网关测试');
      return;
    }
    final credential =
        jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
    final db = await AppDatabase.openInMemory();
    final id = await db.upsertAccount(
      provider: PlatformKind.codearts,
      externalId: credential['account']?['id']?.toString() ?? 'live',
      displayName: credential['account']?['label']?.toString() ?? 'live',
      endpoint: CodeArtsService.defaultEndpoint,
      credential: jsonEncode(credential),
    );
    final status = await CodeArtsService(
      db,
    ).status((await db.getAccountRow(id))!);
    expect(status['source'], 'codearts_delivery');
    expect(status['campaign_id'], CodeArtsService.dailyCampaignId);
    await db.close();
  });
}

BigInt _bigInt(List<int> bytes) {
  var value = BigInt.zero;
  for (final byte in bytes) {
    value = (value << 8) | BigInt.from(byte);
  }
  return value;
}

Map<String, dynamic> _delivery({
  required String status,
  required bool claimable,
}) => {
  'code': 0,
  'data': {
    'items': [
      {
        'campaignId': 34,
        'title': '每日签到领50积分',
        'type': 'USER_LOGIN',
        'claimable': claimable,
        'status': status,
        'benefitAmount': 50,
        'benefitUnit': 'CREDIT',
        'extra': {
          'startTime': DateTime.now()
              .toUtc()
              .subtract(const Duration(days: 1))
              .toIso8601String(),
          'endTime': DateTime.now()
              .toUtc()
              .add(const Duration(days: 1))
              .toIso8601String(),
        },
      },
    ],
  },
};

/// 统计插件响应：只有 `usageTotalPackageCredit` 这条带积分套餐额度。
Map<String, dynamic> _statistics() => {
  'metrics': [
    {'name': 'usageTotalSessions', 'value': 12},
    {
      'name': 'usageTotalPackageCredit',
      'package_credit_amount': 4050.00,
      'package_credit_used': 3976.12,
      'package_credit_remain': 73.88,
      'package_credit_available': 73.88,
      'package_credit_expiring_amount': 50.0,
    },
  ],
  'package': {
    'spec_code': 'codearts.agent.individual.trial',
    'status': 'valid',
    'package_name_cn': '体验版',
    'is_credit_package': true,
    'is_token_package': false,
  },
  'start_date': '2026-12-01',
  'end_date': '2026-12-31',
};

/// 极简 snap-access 网关替身：只认 delivery / claim / statistics 三个路径。
class _FakeGateway {
  _FakeGateway(this._server);

  final HttpServer _server;
  final List<Map<String, Object?>> calls = [];
  Map<String, dynamic> delivery = _delivery(
    status: 'ELIGIBLE',
    claimable: true,
  );

  /// 积分额度接口的状态码；改成 500 可模拟额度接口不可用。
  int statisticsStatus = 200;

  String get endpoint => 'http://127.0.0.1:${_server.port}';

  static Future<_FakeGateway> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final gateway = _FakeGateway(server);
    server.listen(gateway._handle);
    return gateway;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final body = await utf8.decoder.bind(request).join();
    calls.add({
      'method': request.method,
      'path': request.uri.path,
      'query': request.uri.query,
      'authorization': request.headers.value('authorization') ?? '',
      'securityToken': request.headers.value('x-security-token') ?? '',
      'body': body.isEmpty ? const <String, dynamic>{} : jsonDecode(body),
    });

    if (request.uri.path == '/v1/ops/claim') {
      delivery = _delivery(status: 'CLAIMED', claimable: false);
      _json(request, {
        'code': 0,
        'data': {
          'campaignId': 34,
          'status': 'CLAIMED',
          'totalAmount': 50,
          'pointBucket': 'GENERAL',
          'bucketLabel': '通用积分',
          'claimedAt': DateTime.now().toUtc().toIso8601String(),
        },
      });
      return;
    }
    if (request.uri.path == '/snap-manager/v1/statistics/plugin') {
      _json(
        request,
        statisticsStatus == 200
            ? _statistics()
            : {'message': 'statistics unavailable'},
        status: statisticsStatus,
      );
      return;
    }
    if (request.uri.path == '/v1/ops/delivery') {
      _json(request, delivery);
      return;
    }
    _json(request, {'code': 404, 'message': 'not found'}, status: 404);
  }

  void _json(
    HttpRequest request,
    Map<String, dynamic> payload, {
    int status = 200,
  }) {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(payload));
    request.response.close();
  }
}
