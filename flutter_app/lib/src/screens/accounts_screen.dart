import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/account.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/account_actions.dart';
import '../widgets/account_card.dart';
import '../widgets/app_widgets.dart';
import '../widgets/client_status_line.dart';
import '../widgets/responsive.dart';

/// 账号页分组。
///
/// WorkBuddy 与 CodeBuddy 的账号后端是同一套（uid 通用、签到与额度共享），
/// 因此两个分组展示的是同一个账号池；但切换分别针对各自的客户端：
/// WorkBuddy 分组只写 WorkBuddy 客户端，CodeBuddy 分组只写 CodeBuddy 客户端
/// （CLI 与 CodeBuddy 桌面端共用登录态文件，所以切 CodeBuddy 时 CLI 一起生效）。
enum _AccountGroup {
  workbuddy('WorkBuddy', PlatformKind.workbuddy),
  codebuddy('CodeBuddy', PlatformKind.codebuddy),
  trae('Trae', PlatformKind.trae),
  codearts('CodeArts', PlatformKind.codearts);

  const _AccountGroup(this.label, this.client);

  final String label;

  /// 该分组切换的目标客户端。
  final PlatformKind client;

  /// 账号池是共用的：两个品牌分组都能看到全部 WorkBuddy / CodeBuddy 账号。
  bool owns(Account account) =>
      client.familyAccount ? account.provider.familyAccount : account.provider == client;
}

/// 托管账号：按平台分组管理每个账号的签到、定时与启停。
class AccountsScreen extends StatelessWidget {
  const AccountsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final palette = AppTokensScope.of(context);

    return ListView(
      padding: const EdgeInsets.all(AppTokens.space5),
      children: [
        SectionTitle(
          title: '托管账号',
          subtitle: state.desktopSwitchSupported
              ? '每个账号有独立的每日签到时间；WorkBuddy 与 CodeBuddy 是同一个账号池，'
                  '在哪个分组里点切换，就写哪个客户端'
              : '每个账号都有独立的每日签到时间，可在卡片上的「定时」中设置',
          trailing: WrapActions(
            children: [
              OutlinedButton.icon(
                onPressed: state.refreshing ? null : () => AccountActions.refreshAll(context),
                icon: const Icon(Icons.sync_rounded, size: 16),
                label: const Text('刷新状态'),
              ),
              FilledButton.icon(
                onPressed: () => AccountActions.showAddAccountSheet(context),
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('添加账号'),
              ),
            ],
          ),
        ),
        const SizedBox(height: AppTokens.space5),
        if (state.accounts.isEmpty)
          EmptyState(
            icon: Icons.folder_open_outlined,
            title: '还没有托管账号',
            message: '通过官方授权添加 WorkBuddy、Trae 或 CodeArts 账号。',
            action: FilledButton.icon(
              onPressed: () => AccountActions.showAddAccountSheet(context),
              icon: const Icon(Icons.add_rounded, size: 18),
              label: const Text('添加账号'),
            ),
          )
        else
          for (final group in _AccountGroup.values)
            if (state.accounts.any(group.owns)) ...[
              _GroupHeader(group: group),
              const SizedBox(height: AppTokens.space3),
              _GroupBody(group: group),
              const SizedBox(height: AppTokens.space6),
            ],
        if (state.accounts.isNotEmpty)
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => AccountActions.checkinAll(context),
                  icon: const Icon(Icons.done_all_rounded, size: 18),
                  label: const Text('全部账号立即签到'),
                ),
              ),
            ],
          ),
        const SizedBox(height: AppTokens.space4),
        Text(
          '登录态只保存在本机账号库中；每日定时已注册到系统计划任务，应用关闭后依然有效。',
          style: TextStyle(color: palette.textSecondary, fontSize: 12),
        ),
      ],
    );
  }
}

class _GroupHeader extends StatelessWidget {
  const _GroupHeader({required this.group});

  final _AccountGroup group;

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final palette = AppTokensScope.of(context);
    final count = state.accounts.where(group.owns).length;
    final color = palette.colorOf(group.client);
    final info = state.desktopClient(group.client);
    final ready = info?.canSwitch ?? false;
    // 客户端登录态与账号列表放在同一个分组里；平台不支持换号时整块隐藏。
    final showSwitcher = state.desktopClientSupported(group.client) && count > 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Wrap(
                spacing: AppTokens.space2,
                runSpacing: AppTokens.space1,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Container(width: 8, height: 8, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
                  Text(group.label, style: Theme.of(context).textTheme.titleMedium),
                  Text('$count', style: TextStyle(color: palette.textSecondary, fontSize: 12)),
                ],
              ),
            ),
            // 只在右侧给出「能不能切」的结论，具体原因由下面的状态行说明，
            // 避免长文案在窄屏上把标题行撑破。
            if (showSwitcher)
              StatusPill(
                label: ready ? '可切换' : '不可切换',
                color: ready ? palette.success : palette.textSecondary,
                icon: ready ? Icons.link_rounded : Icons.link_off_rounded,
              ),
          ],
        ),
        if (showSwitcher)
          Padding(
            padding: const EdgeInsets.only(left: AppTokens.space4, top: AppTokens.space2),
            child: ClientStatusLine(provider: group.client),
          ),
      ],
    );
  }
}

class _GroupBody extends StatelessWidget {
  const _GroupBody({required this.group});

  final _AccountGroup group;

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final palette = AppTokensScope.of(context);
    final accounts = state.accounts.where(group.owns).toList();
    final canSwitchClient = state.canSwitchClient(group.client);
    if (accounts.isEmpty) {
      return SurfaceCard(
        child: Row(
          children: [
            Icon(Icons.inbox_outlined, color: palette.textSecondary, size: 18),
            const SizedBox(width: AppTokens.space3),
            Expanded(
              child: Text(
                '暂无 ${group.label} 账号',
                style: TextStyle(color: palette.textSecondary, fontSize: 13),
              ),
            ),
            TextButton(
              onPressed: () => AccountActions.startLogin(context, group.client),
              child: const Text('添加'),
            ),
          ],
        ),
      );
    }
    return AdaptiveCardGrid(
      children: [
        for (final account in accounts)
          AccountCard(
            account: account,
            clientProvider: group.client,
            busy: state.isBusy(account.id),
            onCheckin: () => AccountActions.checkin(context, account),
            onRefresh: () => AccountActions.refresh(context, account),
            onSchedule: () => AccountActions.schedule(context, account),
            onToggleEnabled: (value) => AccountActions.toggleEnabled(context, account, value),
            onDelete: () => AccountActions.delete(context, account),
            onSwitchDesktop: canSwitchClient
                ? () => AccountActions.switchDesktop(context, account, group.client)
                : null,
            desktopActive: state.isDesktopActive(account, group.client),
          ),
      ],
    );
  }
}
