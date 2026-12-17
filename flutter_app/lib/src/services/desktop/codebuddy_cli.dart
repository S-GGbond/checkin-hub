import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../util/app_paths.dart';

/// CodeBuddy CLI（`codebuddy` / `cbc`）的进程与登录态辅助。
///
/// CLI 与桌面端插件共用同一个登录态文件
/// （`CodeBuddyExtension/Data/Public/auth/Tencent-Cloud.coding-copilot.info`），
/// 换号写一次文件两边都用新账号。但有两件事必须一起处理，否则切了也不生效：
/// 1. CLI 运行中会在内存里握着旧会话，续期时会把它写回文件；
/// 2. 只要 `.logout-origin.json` 标记还在，CLI 就会把文件里的登录态当成「已主动退出」。
///
/// 所以切换前后要结束 CLI 进程、清掉标记文件。
class CodeBuddyCli {
  CodeBuddyCli._();

  /// 原生安装、全局软链与 npm bin 真身的文件名。
  static const Set<String> _executableNames = {
    'codebuddy',
    'codebuddy.exe',
    'codebuddy-code',
    'codebuddy-code.exe',
    'cbc',
    'cbc.exe',
  };

  /// 通过脚本拉起 CLI 时进程名是运行时本身（`node .../@tencent-ai/codebuddy-code/bin/codebuddy`）。
  static const Set<String> _runtimes = {'node', 'node.exe', 'bun', 'bun.exe', 'deno', 'deno.exe'};

  /// CLI 的配置目录，存在即视为装过 CLI。
  static String get configDir => p.join(AppPaths.home, '.codebuddy');

  static bool get installed => Directory(configDir).existsSync();

  static Future<bool> get running async => (await runningPids()).isNotEmpty;

  /// 正在运行的 CLI 进程（交互会话、后台会话、daemon 都算），只返回进程树根。
  static Future<List<int>> runningPids() async {
    final processes = await _processList();
    final matched = <int>{
      for (final process in processes)
        if (process.pid != pid && _isCli(process.command)) process.pid,
    };
    if (matched.isEmpty) return const [];
    final roots = <int>[
      for (final process in processes)
        if (matched.contains(process.pid) && !matched.contains(process.ppid)) process.pid,
    ];
    return roots.isEmpty ? matched.toList() : roots;
  }

  /// 只认「可执行文件名」和「node 运行时 + CLI 包路径」，
  /// 不按命令行里的关键字模糊匹配，避免把 `grep codebuddy-code` 这类命令一起杀掉。
  static bool _isCli(String command) {
    final tokens = command.split(RegExp(r'\s+')).where((token) => token.isNotEmpty).toList();
    if (tokens.isEmpty) return false;
    final first = p.basename(tokens.first.replaceAll('"', '')).toLowerCase();
    if (_executableNames.contains(first)) return true;
    if (!_runtimes.contains(first)) return false;
    return tokens.skip(1).any((token) {
      final cleaned = token.replaceAll('"', '');
      if (!cleaned.contains('/') && !cleaned.contains('\\')) return false;
      final value = cleaned.toLowerCase().replaceAll('\\', '/');
      // `node .../bin/codebuddy-code`、`node .../@tencent-ai/codebuddy-code/dist/index.js`
      if (_executableNames.contains(p.basename(value))) return true;
      return value.contains('/@tencent-ai/codebuddy-code/');
    });
  }

  /// 结束所有 CLI 进程（TERM → KILL），返回仍未退出的 PID。
  static Future<List<int>> stop() async {
    final initial = await runningPids();
    if (initial.isEmpty) return const [];
    if (Platform.isWindows) {
      // Windows 用 taskkill /T /F 直接结束进程树，退出码 128 表示进程已不存在。
      final left = <int>[];
      for (final id in initial) {
        try {
          final run = await Process.run('taskkill', ['/PID', '$id', '/T', '/F']);
          if (run.exitCode != 0 && run.exitCode != 128) left.add(id);
        } catch (_) {
          left.add(id);
        }
      }
      return left;
    }
    for (final id in initial) {
      try {
        Process.killPid(id, ProcessSignal.sigterm);
      } catch (_) {
        continue;
      }
    }
    var left = await _waitExit(initial, const Duration(seconds: 4));
    if (left.isEmpty) return const [];
    for (final id in left) {
      try {
        Process.killPid(id, ProcessSignal.sigkill);
      } catch (_) {
        continue;
      }
    }
    return _waitExit(left, const Duration(seconds: 3));
  }

  /// 删除 CLI 写在登录态旁边的标记文件。
  ///
  /// `.logout-origin.json` 会让 CLI 忽略文件里的登录态；`.device-report` 只是上报去重标记，
  /// 一并清掉，避免换成新账号后还挂着上一个设备的信息。
  static Future<void> clearMarkers(String authFile) async {
    for (final suffix in const ['.logout-origin.json', '.device-report']) {
      final file = File('$authFile$suffix');
      try {
        if (file.existsSync()) await file.delete();
      } catch (_) {
        // 标记删不掉不影响写入本身，CLI 仍会按文件内容恢复登录态。
      }
    }
  }

  static Future<List<int>> _waitExit(List<int> pids, Duration limit) async {
    final deadline = DateTime.now().add(limit);
    var left = pids.where(_alive).toList();
    while (left.isNotEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 120));
      left = left.where(_alive).toList();
    }
    return left;
  }

  /// 进程是否还活着；僵尸进程按已退出处理，否则 TERM 之后会一直等下去。
  static bool _alive(int id) {
    if (Platform.isLinux) {
      final stat = File('/proc/$id/stat');
      if (!stat.existsSync()) return false;
      try {
        final content = stat.readAsStringSync();
        final end = content.lastIndexOf(')');
        if (end < 0) return true;
        final state = content.substring(end + 1).trim().split(RegExp(r'\s+')).first;
        return state != 'Z';
      } catch (_) {
        return true;
      }
    }
    if (Platform.isMacOS) {
      try {
        final run = Process.runSync('ps', ['-p', '$id', '-o', 'stat=']);
        if (run.exitCode != 0) return false;
        final stat = (run.stdout as String).trim();
        return stat.isNotEmpty && !stat.startsWith('Z');
      } catch (_) {
        return false;
      }
    }
    return true;
  }

  static Future<List<({int pid, int ppid, String command})>> _processList() async {
    final result = <({int pid, int ppid, String command})>[];
    if (Platform.isWindows) {
      final script =
          'Get-CimInstance Win32_Process | '
          'ForEach-Object { "{0}`t{1}`t{2} {3}" -f \$_.ProcessId, '
          '\$_.ParentProcessId, \$_.Name, \$_.CommandLine }';
      try {
        final run = await Process.run('powershell', [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          script,
        ]).timeout(const Duration(seconds: 8));
        if (run.exitCode == 0) {
          for (final line in const LineSplitter().convert(run.stdout as String)) {
            final first = line.indexOf('\t');
            final second = first < 0 ? -1 : line.indexOf('\t', first + 1);
            if (first < 0 || second < 0) continue;
            final id = int.tryParse(line.substring(0, first).trim());
            if (id == null) continue;
            result.add((
              pid: id,
              ppid: int.tryParse(line.substring(first + 1, second).trim()) ?? 0,
              command: line.substring(second + 1),
            ));
          }
        }
      } catch (_) {
        // PowerShell 不可用就当没有 CLI 在跑。
      }
      return result;
    }

    try {
      final run = await Process.run('ps', ['-axo', 'pid=,ppid=,command='])
          .timeout(const Duration(seconds: 5));
      if (run.exitCode != 0) return result;
      for (final line in const LineSplitter().convert(run.stdout as String)) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        final parts = trimmed.split(RegExp(r'\s+'));
        if (parts.length < 3) continue;
        final id = int.tryParse(parts[0]);
        final parent = int.tryParse(parts[1]);
        if (id == null) continue;
        result.add((
          pid: id,
          ppid: parent ?? 0,
          command: parts.skip(2).join(' '),
        ));
      }
    } catch (_) {
      // `ps` 不可用时返回空列表。
    }
    return result;
  }
}
