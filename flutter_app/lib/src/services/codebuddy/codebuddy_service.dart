import '../../models/account.dart';
import '../workbuddy/workbuddy_service.dart';

/// CodeBuddy 平台服务。
///
/// CodeBuddy 与 WorkBuddy 是两套独立的账号体系，但插件登录、签到与用量接口
/// 走的是同一套协议，只是域名与产品名不同，因此直接复用 [WorkBuddyService]。
class CodeBuddyService extends WorkBuddyService {
  CodeBuddyService(super.db) : super(provider: PlatformKind.codebuddy);

  static const String endpoint = WorkBuddyService.codebuddyEndpoint;
}
