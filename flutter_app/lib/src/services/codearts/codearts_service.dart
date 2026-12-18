import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import '../../data/app_database.dart';
import '../../models/account.dart';
import '../../models/login_session.dart';
import '../http_json.dart';

/// 华为云 CodeArts Agent（码道）平台服务：浏览器 OAuth（PKCE + DPoP）登录、
/// 登录态续期、签到状态与每日签到。
///
/// 线协议对齐官方 `huaweicloud.authentication` 扩展与智能体客户端：
/// - 登录：`{portal}/authorize` 授权页 → 本地回环 `/oauth/callback?code=…`
/// - 换 token：`{sts}/v1/oauth2/tokens`（表单 + `DPoP` 头，ES256 JWT）
/// - 业务接口：华为云 AK/SK V1 签名（SDK-HMAC-SHA256）访问 `snap-access`
class CodeArtsService {
  CodeArtsService(this._db);

  final AppDatabase _db;

  /// 国内站默认域名；账号行里存的是同一个基址。
  static const String defaultEndpoint =
      'https://snap-access.cn-north-4.myhuaweicloud.com';
  static const String stsHost = 'https://sts.cn-north-4.myhuaweicloud.com';
  static const String portalHost = 'https://codearts.huaweicloud.com/portal';
  static const String tokenPath = '/v1/oauth2/tokens';
  static const String redirectPath = '/oauth/callback';
  static const String clientId = 'codearts-agent';
  static const String loginPluginName = 'snap_AIIDE';
  static const String apiPluginName = 'snap_vscode';
  static const String pluginVersion = '26.10.0';
  static const String ideName = 'CodeArts Agent';
  static const String ideVersion = '1.109.5';

  /// 「每日签到领50积分」活动的固定 id；服务端也按 `type=USER_LOGIN` 标识。
  static const int dailyCampaignId = 34;

  /// 距离过期不足该时长就提前续期（与官方客户端的安全续期窗口对齐）。
  static const Duration refreshWindow = Duration(minutes: 10);

  static final SecureRandom _random = _createRandom();

  static SecureRandom _createRandom() {
    final seed = Uint8List(32);
    final rng = Random.secure();
    for (var i = 0; i < seed.length; i++) {
      seed[i] = rng.nextInt(256);
    }
    return FortunaRandom()..seed(KeyParameter(seed));
  }

  // ---------------------------------------------------------------------------
  // 登录
  // ---------------------------------------------------------------------------

  Future<LoginSession> startLogin({
    String label = '',
    Duration timeout = const Duration(minutes: 5),
    void Function()? onUpdate,
  }) async {
    final verifier = _randomUrlSafe(96);
    final challenge = _codeChallenge(verifier);
    final dpop = CodeArtsDpopKey.generate();
    final ticket = _hex(16);

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final port = server.port;
    final callback = Completer<Uri>();

    final session = LoginSession(
      id: 'codearts-${DateTime.now().microsecondsSinceEpoch}',
      provider: PlatformKind.codearts,
      authUrl: _loginUrl(port: port, challenge: challenge, ticket: ticket),
      label: label,
      expiresAt: DateTime.now().add(timeout),
    );

    server.listen((request) async {
      if (request.uri.path != redirectPath) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      final ok = request.uri.queryParameters['code'] != null;
      request.response.headers.contentType = ContentType.html;
      request.response.write(
        '<!doctype html><meta charset="utf-8"><title>CodeArts 登录</title>'
        "<body style='font-family:system-ui;text-align:center;padding:60px'>"
        '<h2>${ok ? '登录成功' : '登录失败'}</h2>'
        '<p>可以关闭本页面，回到签到中枢。</p></body>',
      );
      await request.response.close();
      if (!callback.isCompleted) callback.complete(request.uri);
    });

    unawaited(
      _awaitCallback(
        session: session,
        server: server,
        callback: callback,
        port: port,
        verifier: verifier,
        challenge: challenge,
        dpop: dpop,
        timeout: timeout,
        onUpdate: onUpdate,
      ),
    );
    return session;
  }

  String _loginUrl({
    required int port,
    required String challenge,
    required String ticket,
  }) {
    final query = <String, String>{
      'theme': '1',
      'locale': 'zh-cn',
      'uri_scheme': clientId,
      'client_id': clientId,
      'port': '$port',
      'code_challenge': challenge,
      'code_challenge_method': 'SHA-256',
      'ticket_id': ticket,
      'plugin-name': loginPluginName,
      'plugin-version': pluginVersion,
    };
    final encoded = query.entries
        .map(
          (e) =>
              '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
        )
        .join('&');
    return '$portalHost/authorize?$encoded';
  }

  Future<void> _awaitCallback({
    required LoginSession session,
    required HttpServer server,
    required Completer<Uri> callback,
    required int port,
    required String verifier,
    required String challenge,
    required CodeArtsDpopKey dpop,
    required Duration timeout,
    void Function()? onUpdate,
  }) async {
    try {
      final uri = await callback.future.timeout(
        timeout,
        onTimeout: () => throw ApiException('等待登录超时'),
      );
      final params = uri.queryParameters;
      final error = params['error'] ?? params['error_code'];
      if (error != null && error.isNotEmpty) {
        throw ApiException(
          '授权被拒绝: $error ${params['error_description'] ?? ''}',
        );
      }
      final code = params['code'];
      if (code == null || code.isEmpty) throw ApiException('回跳未携带授权码');

      session
        ..status = LoginStatus.exchanging
        ..message = '正在换取登录凭证';
      onUpdate?.call();

      final token = await _requestToken({
        'client_id': clientId,
        'code': code,
        'code_verifier': verifier,
        'grant_type': 'authorization_code',
        'redirect_uri': 'http://127.0.0.1:$port$redirectPath',
      }, dpop);

      session.message = '正在获取账号信息';
      onUpdate?.call();

      final credential = _credentialFromToken(token, verifier, challenge, dpop);
      final user = await _fetchUser(defaultEndpoint, credential);
      final userId = user['user_id']?.toString() ?? '';
      final userName =
          user['user_name']?.toString() ??
          user['domain_name']?.toString() ??
          '';
      if (userId.isEmpty) throw ApiException('获取账号信息失败: 未返回用户 id');
      credential['account'] = {'id': userId, 'label': userName};
      credential['domainId'] = user['domain_id']?.toString() ?? '';

      final displayName = userName.isNotEmpty ? userName : userId;
      final id = await _db.upsertAccount(
        provider: PlatformKind.codearts,
        externalId: userId,
        displayName: displayName,
        endpoint: defaultEndpoint,
        credential: jsonEncode(credential),
        label: session.label,
      );
      await _db.addLog(
        id,
        PlatformKind.codearts,
        action: 'login',
        ok: true,
        message: '登录成功',
        payload: {'display_name': displayName},
      );
      session
        ..status = LoginStatus.success
        ..message = '登录成功'
        ..accountId = id
        ..accountName = displayName;
    } catch (error) {
      session
        ..status = LoginStatus.failed
        ..message = error is ApiException ? error.message : error.toString();
    } finally {
      // 超时、授权被拒等异常路径同样要释放回环端口。
      try {
        await server.close(force: true);
      } catch (_) {
        // 已经关闭过就忽略。
      }
      onUpdate?.call();
    }
  }

  Map<String, dynamic> _credentialFromToken(
    Map<String, dynamic> token,
    String verifier,
    String challenge,
    CodeArtsDpopKey dpop,
  ) {
    final credentials = (token['credentials'] as Map).cast<String, dynamic>();
    final accessKey = credentials['access_key_id']?.toString() ?? '';
    final secretKey = credentials['secret_access_key']?.toString() ?? '';
    final securityToken = credentials['security_token']?.toString() ?? '';
    if (accessKey.isEmpty || secretKey.isEmpty || securityToken.isEmpty) {
      throw ApiException('换取登录凭证失败: 响应缺少 AK/SK/STS');
    }
    return {
      'account': {'id': '', 'label': ''},
      'scopes': <String>[],
      'accessToken': '',
      'accessKey': accessKey,
      'secretKey': secretKey,
      'securitytoken': securityToken,
      'expires_at': credentials['expiration']?.toString() ?? '',
      'domainId': '',
      'loginContext': {
        'pkcePair': {
          'codeVerifier': verifier,
          'codeChallenge': challenge,
          'codeChallengeMethod': 'SHA-256',
        },
        'dpopKeyPair': {
          'privateKeyJwk': dpop.privateJwk,
          'publicKeyJwk': dpop.publicJwk,
        },
      },
      'refresh_token': token['refresh_token']?.toString() ?? '',
    };
  }

  /// 用授权码或 refresh_token 换取临时 AK/SK/STS。
  Future<Map<String, dynamic>> _requestToken(
    Map<String, String> fields,
    CodeArtsDpopKey dpop,
  ) async {
    final url = '$stsHost$tokenPath';
    final body = fields.entries
        .map(
          (e) =>
              '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
        )
        .join('&');
    final result = await HttpJson.send(
      url,
      headers: {
        'DPoP': dpop.signJwt(htm: 'POST', htu: url),
        'Content-Type': 'application/x-www-form-urlencoded',
        'Accept': 'application/json',
      },
      body: body,
    );
    if (!result.ok || result.body['credentials'] is! Map) {
      final message =
          result.body['error_description'] ??
          result.body['error'] ??
          result.body['message'] ??
          'HTTP ${result.status}';
      throw ApiException('换取登录凭证失败: $message');
    }
    return result.body;
  }

  Future<Map<String, dynamic>> _fetchUser(
    String endpoint,
    Map<String, dynamic> credential,
  ) async {
    final result = await _signedSend(
      endpoint,
      'GET',
      '/snap-manager/v1/current/user',
      credential,
    );
    final data = result.body;
    if (!result.ok || data['user_id'] == null) {
      throw ApiException('获取账号信息失败: HTTP ${result.status}');
    }
    return data;
  }

  // ---------------------------------------------------------------------------
  // 登录态续期
  // ---------------------------------------------------------------------------

  static Map<String, dynamic> _credential(Map<String, Object?> row) {
    final decoded = jsonDecode(row['credential'] as String);
    if (decoded is! Map) throw ApiException('账号凭据格式异常');
    return decoded.cast<String, dynamic>();
  }

  Future<Map<String, dynamic>> _refresh(
    Map<String, Object?> row,
    Map<String, dynamic> credential,
  ) async {
    final refreshToken = credential['refresh_token']?.toString();
    if (refreshToken == null || refreshToken.isEmpty) {
      throw ApiException('登录态已过期，请重新登录');
    }
    final context =
        (credential['loginContext'] as Map?)?.cast<String, dynamic>() ??
        const {};
    final keyPair = (context['dpopKeyPair'] as Map?)?.cast<String, dynamic>();
    final privateJwk = keyPair?['privateKeyJwk'];
    if (privateJwk is! Map) throw ApiException('登录态缺少 DPoP 私钥，请重新登录');
    final verifier = ((context['pkcePair'] as Map?)?['codeVerifier'] ?? '')
        .toString();

    final token = await _requestToken({
      'client_id': clientId,
      'code_verifier': verifier,
      'grant_type': 'refresh_token',
      'refresh_token': refreshToken,
    }, CodeArtsDpopKey.fromJson(privateJwk.cast<String, dynamic>()));

    final credentials = (token['credentials'] as Map).cast<String, dynamic>();
    credential['accessKey'] =
        credentials['access_key_id']?.toString() ?? credential['accessKey'];
    credential['secretKey'] =
        credentials['secret_access_key']?.toString() ?? credential['secretKey'];
    credential['securitytoken'] =
        credentials['security_token']?.toString() ??
        credential['securitytoken'];
    credential['expires_at'] =
        credentials['expiration']?.toString() ?? credential['expires_at'];
    final newRefresh = token['refresh_token']?.toString();
    if (newRefresh != null && newRefresh.isNotEmpty) {
      credential['refresh_token'] = newRefresh;
    }
    await _db.updateCredential(
      row['id'] as int,
      credential: jsonEncode(credential),
    );
    return credential;
  }

  Future<Map<String, dynamic>> _ensureFresh(Map<String, Object?> row) async {
    final credential = _credential(row);
    final expires = DateTime.tryParse(
      credential['expires_at']?.toString() ?? '',
    )?.toUtc();
    if (expires == null ||
        expires.difference(DateTime.now().toUtc()) > refreshWindow) {
      return credential;
    }
    return _refresh(row, credential);
  }

  // ---------------------------------------------------------------------------
  // 签名请求
  // ---------------------------------------------------------------------------

  static Map<String, String> _baseHeaders() => {
    'content-type': 'application/json',
    'accept': 'application/json',
    'x-snap-traceid': _hex(16),
    'agent-type': 'PromptCenter',
    'x-language': 'zh-cn',
    'ide-name': ideName,
    'ide-version': ideVersion,
    'plugin-name': apiPluginName,
    'plugin-version': pluginVersion,
  };

  static String _baseUrl(String endpoint) {
    var value = endpoint.trim();
    if (value.isEmpty) value = defaultEndpoint;
    if (!value.contains('://')) value = 'https://$value';
    return value.replaceAll(RegExp(r'/+$'), '');
  }

  Future<JsonResult> _signedSend(
    String endpoint,
    String method,
    String path,
    Map<String, dynamic> credential, {
    Map<String, dynamic>? body,
  }) async {
    final url = Uri.parse('${_baseUrl(endpoint)}$path');
    final payload = body == null
        ? const <int>[]
        : utf8.encode(jsonEncode(body));
    final headers = CodeArtsSigner.sign(
      method: method,
      url: url,
      headers: _baseHeaders(),
      body: payload,
      accessKey: credential['accessKey']?.toString() ?? '',
      secretKey: credential['secretKey']?.toString() ?? '',
      securityToken: credential['securitytoken']?.toString() ?? '',
    );
    return HttpJson.send(
      url.toString(),
      method: method,
      headers: headers,
      body: body == null ? null : utf8.decode(payload),
    );
  }

  // ---------------------------------------------------------------------------
  // 签到状态与签到
  // ---------------------------------------------------------------------------

  /// 拉取活动列表并解析出每日签到状态，顺带返回（可能已续期的）登录态。
  Future<(Map<String, dynamic> status, Map<String, dynamic> credential)>
  _loadStatus(Map<String, Object?> row) async {
    final endpoint = row['endpoint']?.toString() ?? defaultEndpoint;
    var credential = await _ensureFresh(row);
    var result = await _signedSend(
      endpoint,
      'GET',
      '/v1/ops/delivery?channel=IDE',
      credential,
    );
    if (result.status == 401 || result.status == 403) {
      credential = await _refresh(row, credential);
      result = await _signedSend(
        endpoint,
        'GET',
        '/v1/ops/delivery?channel=IDE',
        credential,
      );
    }
    final code = (result.body['code'] as num?)?.toInt();
    if (!result.ok ||
        (code != null && code != 0) ||
        result.body['data'] is! Map) {
      final message =
          result.body['message'] ??
          result.body['msg'] ??
          'HTTP ${result.status}';
      throw ApiException('查询签到状态失败: $message');
    }
    final status = _parseDelivery(result.body);
    final usage = await _fetchUsage(endpoint, credential);
    if (usage != null) status['usage'] = usage;
    return (status, credential);
  }

  /// 积分额度来自统计插件：`usageTotalPackageCredit` 里带总额、已用与剩余。
  /// 额度接口失败不应影响签到，失败时返回 null。
  Future<Map<String, dynamic>?> _fetchUsage(
    String endpoint,
    Map<String, dynamic> credential,
  ) async {
    try {
      final result = await _signedSend(
        endpoint,
        'GET',
        '/snap-manager/v1/statistics/plugin',
        credential,
      );
      if (!result.ok) return null;
      return _parseUsage(result.body);
    } catch (_) {
      return null;
    }
  }

  static Map<String, dynamic>? _parseUsage(Map<String, dynamic> body) {
    final metrics = body['metrics'];
    if (metrics is! List) return null;
    Map<dynamic, dynamic>? total;
    for (final raw in metrics) {
      if (raw is Map && raw['name'] == 'usageTotalPackageCredit') {
        total = raw;
        break;
      }
    }
    if (total == null) return null;
    final amount = _numOf(total['package_credit_amount']);
    final used = _numOf(total['package_credit_used']);
    final left =
        _numOf(total['package_credit_available']) ??
        _numOf(total['package_credit_remain']);
    if (amount == null && left == null) return null;
    return {
      'creditsTotal': amount,
      'creditsLeft': left,
      'creditsUsed': used,
      'unlimited': false,
    };
  }

  static Map<String, dynamic> _parseDelivery(Map<String, dynamic> body) {
    final data = (body['data'] as Map).cast<String, dynamic>();
    final items = (data['items'] as List?) ?? const [];
    final campaigns = <Map<String, dynamic>>[];
    Map<String, dynamic>? daily;
    for (final raw in items) {
      if (raw is! Map) continue;
      final item = raw.cast<String, dynamic>();
      final type = item['type']?.toString() ?? '';
      campaigns.add({
        'campaignId': item['campaignId'],
        'title': item['title']?.toString() ?? '',
        'type': type,
        'status': item['status']?.toString() ?? '',
        'claimable': item['claimable'] == true,
        'benefitAmount': item['benefitAmount'],
        'benefitUnit': item['benefitUnit']?.toString() ?? '',
      });
      if (daily == null &&
          (type == 'USER_LOGIN' ||
              _intOf(item['campaignId']) == dailyCampaignId)) {
        daily = item;
      }
    }
    if (daily == null) {
      return {
        'source': 'codearts_delivery',
        'checked_in': false,
        'active': false,
        'campaigns': campaigns,
      };
    }

    final statusText = daily['status']?.toString() ?? '';
    final claimed = const {
      'CLAIMED',
      'CONFIRMED',
      'CONSUMED',
    }.contains(statusText);
    final extra = daily['extra'] is Map ? (daily['extra'] as Map) : const {};
    final start = DateTime.tryParse(extra['startTime']?.toString() ?? '');
    final end = DateTime.tryParse(extra['endTime']?.toString() ?? '');
    final now = DateTime.now().toUtc();
    final active =
        (start == null || now.isAfter(start)) &&
        (end == null || now.isBefore(end));
    return {
      'source': 'codearts_delivery',
      'checked_in': claimed,
      'active': active,
      'campaign_id': daily['campaignId'],
      'campaign_title': daily['title']?.toString() ?? '',
      'campaign_status': statusText,
      'claimable': daily['claimable'] == true,
      'benefit_amount': daily['benefitAmount'],
      'benefit_unit': daily['benefitUnit']?.toString() ?? '',
      'start_time': extra['startTime'],
      'end_time': extra['endTime'],
      'campaigns': campaigns,
    };
  }

  Future<Map<String, dynamic>> status(Map<String, Object?> row) async {
    final (result, _) = await _loadStatus(row);
    await _db.updateStatus(row['id'] as int, result);
    return result;
  }

  Future<Map<String, dynamic>> checkin(Map<String, Object?> row) async {
    final endpoint = row['endpoint']?.toString() ?? defaultEndpoint;
    var (statusPayload, credential) = await _loadStatus(row);

    final String action;
    var ok = true;
    String message;
    Map<String, dynamic>? claim;
    final campaignId = _intOf(statusPayload['campaign_id']);

    if (campaignId == null) {
      action = 'skip';
      message = '未找到每日签到活动';
    } else if (statusPayload['active'] != true) {
      action = 'skip';
      message = '签到活动未开启';
    } else if (statusPayload['checked_in'] == true) {
      action = 'already';
      message = '今日已签到';
    } else if (statusPayload['claimable'] != true) {
      action = 'skip';
      message = '当前不可领取';
    } else {
      final result = await _signedSend(
        endpoint,
        'POST',
        '/v1/ops/claim',
        credential,
        body: {
          'campaignId': campaignId,
          'idempotentKey':
              'claim_${campaignId}_${DateTime.now().millisecondsSinceEpoch}',
          'channel': 'IDE',
        },
      );
      final data = result.body['data'];
      if (result.ok &&
          (result.body['code'] as num?)?.toInt() == 0 &&
          data is Map) {
        claim = data.cast<String, dynamic>();
        final amount = claim['totalAmount'] ?? statusPayload['benefit_amount'];
        action = 'claim';
        message = amount == null ? '签到成功' : '签到成功，获得 ${_trimNumber(amount)} 积分';
      } else {
        final text = (result.body['message'] ?? result.body['msg'] ?? '签到失败')
            .toString();
        if (text.contains('已领取') ||
            text.contains('重复') ||
            text.contains('已签到')) {
          action = 'already';
          message = '今日已签到';
        } else {
          claim = null;
          action = 'claim';
          ok = false;
          message = '签到失败: $text';
        }
      }
      // 无论领取结果如何都重新拉一次状态，让卡片上的「今日已签到」与服务端一致。
      (statusPayload, credential) = await _loadStatus(row);
    }

    await _db.updateStatus(row['id'] as int, statusPayload);
    await _db.updateCheckin(row['id'] as int, ok: ok, message: message);
    final result = {
      'action': action,
      'ok': ok,
      'message': message,
      if (claim != null) 'claim': claim,
      'status': statusPayload,
    };
    await _db.addLog(
      row['id'] as int,
      PlatformKind.codearts,
      action: action,
      ok: ok,
      message: message,
      payload: result,
    );
    return result;
  }

  // ---------------------------------------------------------------------------
  // 工具
  // ---------------------------------------------------------------------------

  static int? _intOf(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '');
  }

  static num? _numOf(Object? value) {
    if (value is num) return value;
    return num.tryParse(value?.toString() ?? '');
  }

  static String _trimNumber(Object value) {
    final number = value is num ? value : num.tryParse(value.toString());
    if (number == null) return value.toString();
    if (number == number.roundToDouble()) return number.round().toString();
    return number.toStringAsFixed(2);
  }

  static String _hex(int byteLength) {
    final bytes = _random.nextBytes(byteLength);
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static String _codeChallenge(String verifier) {
    final digest = SHA256Digest().process(
      Uint8List.fromList(utf8.encode(verifier)),
    );
    return base64Url.encode(digest).replaceAll('=', '');
  }

  static String _randomUrlSafe(int byteLength) =>
      base64Url.encode(_random.nextBytes(byteLength)).replaceAll('=', '');
}

/// 华为云 API 网关的 AK/SK V1 签名（SDK-HMAC-SHA256）。
///
/// 与官方 `signer` 逐字节一致：路径每段单独 URL 编码并补尾斜杠，query 按键值
/// 排序后再编码，参与签名的所有 header 一律小写并按名字排序。
class CodeArtsSigner {
  CodeArtsSigner._();

  static Map<String, String> sign({
    required String method,
    required Uri url,
    required Map<String, String> headers,
    required List<int> body,
    required String accessKey,
    required String secretKey,
    required String securityToken,
    String? date,
  }) {
    final signed = <String, String>{
      for (final entry in headers.entries) entry.key.toLowerCase(): entry.value,
    };
    signed['host'] = url.host;
    signed['x-sdk-date'] = date ?? sdkDate(DateTime.now().toUtc());
    signed['x-security-token'] = securityToken;

    final names = signed.keys.toList()..sort();
    final canonicalHeaders = names
        .map((name) => '$name:${signed[name]!.trim()}\n')
        .join();
    final canonicalRequest = [
      method.toUpperCase(),
      canonicalUri(url.path),
      canonicalQuery(url),
      canonicalHeaders,
      names.join(';'),
      _sha256Hex(body),
    ].join('\n');
    final stringToSign = [
      'SDK-HMAC-SHA256',
      signed['x-sdk-date']!,
      _sha256Hex(utf8.encode(canonicalRequest)),
    ].join('\n');
    final signature = _hmacSha256Hex(secretKey, stringToSign);
    signed['authorization'] =
        'SDK-HMAC-SHA256 Access=$accessKey, SignedHeaders=${names.join(';')}, Signature=$signature';
    return signed;
  }

  static String sdkDate(DateTime utc) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${utc.year}${two(utc.month)}${two(utc.day)}'
        'T${two(utc.hour)}${two(utc.minute)}${two(utc.second)}Z';
  }

  /// 每段单独编码后拼回，并保证以 `/` 结尾（网关的 canonical URI 规则）。
  static String canonicalUri(String path) {
    var uri = path.split('/').map(_encode).join('/');
    if (!uri.endsWith('/')) uri = '$uri/';
    return uri;
  }

  static String canonicalQuery(Uri url) {
    final params = url.queryParametersAll;
    if (params.isEmpty) return '';
    final keys = params.keys.toList()..sort();
    final pairs = <String>[];
    for (final key in keys) {
      final values = [...params[key]!]..sort();
      for (final value in values) {
        pairs.add('${_encode(key)}=${_encode(value)}');
      }
    }
    return pairs.join('&');
  }

  static String _encode(String value) {
    const safe =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~';
    final buffer = StringBuffer();
    for (final byte in utf8.encode(value)) {
      final char = String.fromCharCode(byte);
      if (safe.contains(char)) {
        buffer.write(char);
      } else {
        buffer.write(
          '%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}',
        );
      }
    }
    return buffer.toString();
  }

  static String _sha256Hex(List<int> data) {
    final digest = SHA256Digest().process(Uint8List.fromList(data));
    return digest.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static String _hmacSha256Hex(String key, String data) {
    final mac = HMac(SHA256Digest(), 64)
      ..init(KeyParameter(Uint8List.fromList(utf8.encode(key))));
    final digest = mac.process(Uint8List.fromList(utf8.encode(data)));
    return digest.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }
}

/// DPoP（ES256）密钥：登录与续期都必须用同一把 P-256 私钥签名。
class CodeArtsDpopKey {
  CodeArtsDpopKey._(this.d, this.x, this.y);

  final BigInt d;
  final BigInt x;
  final BigInt y;

  static final ECCurve_prime256v1 _curve = ECCurve_prime256v1();

  static final SecureRandom _random = CodeArtsService._random;

  static CodeArtsDpopKey generate() {
    final generator = ECKeyGenerator()
      ..init(ParametersWithRandom(ECKeyGeneratorParameters(_curve), _random));
    final pair = generator.generateKeyPair();
    final private = pair.privateKey as ECPrivateKey;
    final public = pair.publicKey as ECPublicKey;
    final d = private.d;
    final qx = public.Q?.x?.toBigInteger();
    final qy = public.Q?.y?.toBigInteger();
    if (d == null || qx == null || qy == null) {
      throw StateError('DPoP 密钥生成失败');
    }
    return CodeArtsDpopKey._(d, qx, qy);
  }

  factory CodeArtsDpopKey.fromJson(Map<String, dynamic> jwk) {
    final d = _fromBase64Url(jwk['d']?.toString() ?? '');
    final x = _fromBase64Url(jwk['x']?.toString() ?? '');
    final y = _fromBase64Url(jwk['y']?.toString() ?? '');
    return CodeArtsDpopKey._(d, x, y);
  }

  Map<String, String> get publicJwk => {
    'kty': 'EC',
    'x': _toBase64Url(x),
    'y': _toBase64Url(y),
    'crv': 'P-256',
  };

  Map<String, String> get privateJwk => {...publicJwk, 'd': _toBase64Url(d)};

  /// 生成 `DPoP` 请求头：受保护头带公钥 JWK，载荷绑定方法/地址与一次性 jti。
  String signJwt({required String htm, required String htu}) {
    final header = {'alg': 'ES256', 'typ': 'dpop+jwt', 'jwk': publicJwk};
    final payload = {
      'htm': htm,
      'htu': htu,
      'iat': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'jti': _hex(32),
    };
    final signingInput = '${_base64UrlJson(header)}.${_base64UrlJson(payload)}';
    final signature = _sign(utf8.encode(signingInput));
    return '$signingInput.${base64Url.encode(signature).replaceAll('=', '')}';
  }

  Uint8List _sign(List<int> message) {
    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64));
    signer.init(true, PrivateKeyParameter(ECPrivateKey(d, _curve)));
    final signature =
        signer.generateSignature(Uint8List.fromList(message)) as ECSignature;
    final out = Uint8List(64);
    out.setAll(0, _fixed(signature.r));
    out.setAll(32, _fixed(signature.s));
    return out;
  }

  static Uint8List _fixed(BigInt value) {
    final bytes = Uint8List(32);
    var current = value;
    for (var i = 31; i >= 0; i--) {
      bytes[i] = (current & BigInt.from(0xFF)).toInt();
      current = current >> 8;
    }
    return bytes;
  }

  static String _toBase64Url(BigInt value) =>
      base64Url.encode(_fixed(value)).replaceAll('=', '');

  static BigInt _fromBase64Url(String value) {
    if (value.isEmpty) throw const FormatException('DPoP 私钥缺少参数');
    final bytes = base64Url.decode(base64Url.normalize(value));
    var result = BigInt.zero;
    for (final byte in bytes) {
      result = (result << 8) | BigInt.from(byte);
    }
    return result;
  }

  static String _base64UrlJson(Map<String, dynamic> value) =>
      base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');

  static String _hex(int byteLength) {
    final bytes = _random.nextBytes(byteLength);
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }
}
