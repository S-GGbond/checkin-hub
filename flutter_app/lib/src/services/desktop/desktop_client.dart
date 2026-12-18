import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../models/account.dart';
import '../../util/app_paths.dart';
import 'codearts_session.dart';

/// 桌面客户端（Trae CN / WorkBuddy）的定位、进程与文件写入。
///
/// 只覆盖桌面平台：Android / iOS 上所有方法都返回「不支持」，
/// 由调用方隐藏入口，不做任何降级尝试。
class DesktopClient {
  DesktopClient._();

  /// 目前实现的两端都基于 Electron，仅 Windows / Linux / macOS 有意义。
  static bool get supported => Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  static bool supports(PlatformKind provider) => supported;

  static const String traeAuthKey = 'iCubeAuthInfo://icube.cloudide';

  static const List<String> _traeVariants = ['Trae CN', 'TRAE SOLO CN', 'Trae', 'TRAE SOLO'];

  static String get _home => AppPaths.home;

  static String get _appData => Platform.environment['APPDATA'] ?? '';
  static String get _localAppData => Platform.environment['LOCALAPPDATA'] ?? '';

  // ---------------------------------------------------------------------------
  // 登录态文件
  // ---------------------------------------------------------------------------

  static List<String> traeAuthFiles() {
    final files = <String>[];
    for (final name in _traeVariants) {
      if (Platform.isWindows) {
        files.add(p.join(_appData, name, 'User', 'globalStorage', 'storage.json'));
        files.add(p.join(_localAppData, name, 'User', 'globalStorage', 'storage.json'));
      } else if (Platform.isMacOS) {
        files.add(p.join(_home, 'Library', 'Application Support', name, 'User', 'globalStorage', 'storage.json'));
      } else {
        files.add(p.join(_home, '.config', name, 'User', 'globalStorage', 'storage.json'));
      }
    }
    return files.where((file) => File(file).existsSync()).toList();
  }

  /// WorkBuddy 的登录态：插件目录里的 `workbuddy-desktop.info`，信封加密。
  static List<String> workbuddyAuthFiles() => _extensionAuthFiles('workbuddy-desktop.info');

  /// CodeBuddy 的登录态：同一个插件目录，文件名不同，且是明文 JSON。
  ///
  /// CodeBuddy 与 WorkBuddy 是两套账号体系（域名、uid 都不同），
  /// 因此登录态文件各自独立，互不影响。
  static List<String> codebuddyAuthFiles() =>
      _extensionAuthFiles('Tencent-Cloud.coding-copilot.info');

  /// CodeArts Agent（VS Code fork）的登录态：SecretStorage 存在
  /// `User/globalStorage/state.vscdb` 的 `ItemTable` 里，值是 safeStorage 密文。
  static List<String> codeartsAuthFiles() => CodeArtsSessionStore.candidatePaths()
      .where((file) => File(file).existsSync())
      .toList();

  static List<String> _extensionAuthFiles(String name) {
    final rel = 'CodeBuddyExtension/Data/Public/auth/$name';
    final files = <String>[];
    if (Platform.isWindows) {
      files.add(p.join(_localAppData, rel));
      files.add(p.join(_appData, rel));
    } else if (Platform.isMacOS) {
      files.add(p.join(_home, 'Library', 'Application Support', rel));
    } else {
      files.add(p.join(_home, '.local', 'share', rel));
      files.add(p.join(_home, '.config', rel));
    }
    return files.where((file) => File(file).existsSync()).toList();
  }

  // ---------------------------------------------------------------------------
  // 主程序
  // ---------------------------------------------------------------------------

  static final Map<PlatformKind, String?> _executableCache = {};

  /// 定位客户端主程序。
  ///
  /// [refresh] 为真时丢弃缓存重新探测（用户在界面上点「重新探测」时才需要）；
  /// 内部的定时刷新/切换后刷新都走缓存，避免反复做安装目录搜索拖慢界面。
  static Future<String?> executable(PlatformKind provider, {bool refresh = false}) async {
    if (refresh) _executableCache.remove(provider);
    if (_executableCache.containsKey(provider)) return _executableCache[provider];
    final found = switch (provider) {
          PlatformKind.trae => await _findTrae(),
          PlatformKind.codebuddy => await _findCodebuddy(),
          PlatformKind.workbuddy => await _findWorkbuddy(),
          PlatformKind.codearts => await _findCodearts(),
        } ??
        await _runningExecutable(provider);
    _executableCache[provider] = found;
    return found;
  }

  /// 安装路径不在候选列表里时，从正在运行的进程反查主程序路径。
  ///
  /// Windows 上没有 `/proc`，用 PowerShell 取 `Get-Process().Path`；
  /// Linux 直接读 `/proc/<pid>/exe`；macOS 用 `ps` 取命令行首段。
  static Future<String?> _runningExecutable(PlatformKind provider) async {
    if (Platform.isWindows) {
      final name = switch (provider) {
        PlatformKind.trae => 'Trae*',
        PlatformKind.codebuddy => 'CodeBuddy*',
        PlatformKind.workbuddy => 'WorkBuddy',
        PlatformKind.codearts => 'CodeArts*',
      };
      final script = "\$p = Get-Process -ErrorAction SilentlyContinue | "
          "Where-Object { \$_.ProcessName -like '$name' } | Select-Object -First 1; "
          "if (\$p) { \$p.Path }";
      try {
        final result = await Process.run('powershell', ['-NoProfile', '-NonInteractive', '-Command', script]);
        if (result.exitCode == 0) {
          final found = (result.stdout as String).trim();
          if (found.isNotEmpty && File(found).existsSync()) return found;
        }
      } catch (_) {
        // PowerShell 不可用时放弃
      }
      return null;
    }
    for (final pid in await runningPids(provider)) {
      try {
        if (Platform.isLinux) {
          final target = File('/proc/$pid/exe').resolveSymbolicLinksSync();
          if (File(target).existsSync()) return target;
        } else {
          final result = await Process.run('ps', ['-p', '$pid', '-o', 'command=']);
          final command = (result.stdout as String).trim();
          final first = command.split(RegExp(r'\s')).firstWhere((part) => part.isNotEmpty, orElse: () => '');
          if (first.isNotEmpty && File(first).existsSync()) return first;
        }
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  static void clearCache() => _executableCache.clear();

  static Future<String?> _findTrae() async {
    final candidates = <String>[];
    if (Platform.isWindows) {
      for (final name in ['Trae CN', 'Trae']) {
        candidates.add(p.join(_localAppData, 'Programs', name, '$name.exe'));
        candidates.add(p.join(Platform.environment['PROGRAMFILES'] ?? '', name, '$name.exe'));
        candidates.add(p.join(Platform.environment['PROGRAMFILES(X86)'] ?? '', name, '$name.exe'));
      }
    } else if (Platform.isMacOS) {
      candidates.addAll([
        '/Applications/Trae CN.app/Contents/MacOS/Electron',
        p.join(_home, 'Applications', 'Trae CN.app', 'Contents', 'MacOS', 'Electron'),
      ]);
    } else {
      candidates.addAll([
        '/usr/share/trae-cn/trae-cn',
        '/usr/share/trae/trae',
        '/opt/trae-cn/trae-cn',
        '/opt/trae/trae',
        '/usr/lib/trae-cn/trae-cn',
        p.join(_home, '.local', 'share', 'trae-cn', 'trae-cn'),
      ]);
    }
    return _firstFile(candidates) ?? await _which(['trae-cn', 'trae']);
  }

  static Future<String?> _findWorkbuddy() async {
    final candidates = <String>[];
    if (Platform.isWindows) {
      candidates.addAll([
        p.join(_localAppData, 'Programs', 'WorkBuddy', 'WorkBuddy.exe'),
        p.join(Platform.environment['PROGRAMFILES'] ?? '', 'WorkBuddy', 'WorkBuddy.exe'),
        p.join(Platform.environment['PROGRAMFILES(X86)'] ?? '', 'WorkBuddy', 'WorkBuddy.exe'),
      ]);
    } else if (Platform.isMacOS) {
      candidates.addAll([
        '/Applications/WorkBuddy.app/Contents/MacOS/WorkBuddy',
        '/Applications/WorkBuddy.app/Contents/MacOS/Electron',
        p.join(_home, 'Applications', 'WorkBuddy.app', 'Contents', 'MacOS', 'WorkBuddy'),
      ]);
    } else {
      candidates.addAll([
        '/opt/workbuddy/workbuddy',
        '/usr/lib/workbuddy/workbuddy',
        '/usr/share/workbuddy/workbuddy',
        '/usr/local/workbuddy/workbuddy',
        p.join(_home, '.local', 'opt', 'workbuddy', 'workbuddy'),
      ]);
    }
    return _firstFile(candidates) ??
        await _which(['workbuddy']) ??
        (Platform.isLinux
            ? await _searchExecutable(['/var/lib/apm', '/opt', '/usr/lib', '/usr/share'], 'workbuddy')
            : null);
  }

  /// CodeBuddy 桌面端（CodeBuddy CN）。Linux 上的可执行文件名是 `buddycn`。
  static Future<String?> _findCodebuddy() async {
    final candidates = <String>[];
    if (Platform.isWindows) {
      for (final name in ['CodeBuddy CN', 'CodeBuddy']) {
        candidates.add(p.join(_localAppData, 'Programs', name, '$name.exe'));
        candidates.add(p.join(Platform.environment['PROGRAMFILES'] ?? '', name, '$name.exe'));
        candidates.add(p.join(Platform.environment['PROGRAMFILES(X86)'] ?? '', name, '$name.exe'));
      }
    } else if (Platform.isMacOS) {
      for (final name in ['CodeBuddy CN', 'CodeBuddy']) {
        candidates.add('/Applications/$name.app/Contents/MacOS/$name');
        candidates.add(p.join(_home, 'Applications', '$name.app', 'Contents', 'MacOS', name));
      }
      candidates.add('/Applications/CodeBuddy CN.app/Contents/MacOS/Electron');
    } else {
      candidates.addAll([
        '/usr/share/buddycn/buddycn',
        '/opt/buddycn/buddycn',
        '/usr/lib/buddycn/buddycn',
        '/usr/local/buddycn/buddycn',
        p.join(_home, '.local', 'opt', 'buddycn', 'buddycn'),
      ]);
    }
    return _firstFile(candidates) ??
        await _which(['buddycn', 'codebuddy']) ??
        (Platform.isLinux
            ? await _searchExecutable(['/var/lib/apm', '/opt', '/usr/lib', '/usr/share'], 'buddycn')
            : null);
  }

  /// CodeArts Agent（华为云码道）。Linux 上的可执行文件名是 `codearts-agent`。
  static Future<String?> _findCodearts() async {
    final candidates = <String>[];
    if (Platform.isWindows) {
      for (final exe in ['CodeArts Agent.exe', 'codearts-agent.exe']) {
        candidates.add(p.join(_localAppData, 'Programs', 'CodeArts Agent', exe));
        candidates.add(p.join(Platform.environment['PROGRAMFILES'] ?? '', 'CodeArts Agent', exe));
        candidates.add(p.join(Platform.environment['PROGRAMFILES(X86)'] ?? '', 'CodeArts Agent', exe));
      }
    } else if (Platform.isMacOS) {
      for (final name in ['CodeArts Agent', 'codearts-agent']) {
        candidates.add('/Applications/$name.app/Contents/MacOS/$name');
        candidates.add(p.join(_home, 'Applications', '$name.app', 'Contents', 'MacOS', name));
      }
      candidates.add('/Applications/CodeArts Agent.app/Contents/MacOS/Electron');
    } else {
      candidates.addAll([
        '/usr/share/codearts-agent/codearts-agent',
        '/opt/codearts-agent/codearts-agent',
        '/usr/lib/codearts-agent/codearts-agent',
        '/usr/local/codearts-agent/codearts-agent',
        p.join(_home, '.local', 'share', 'codearts-agent', 'codearts-agent'),
      ]);
    }
    return _firstFile(candidates) ?? await _which(['codearts-agent']);
  }

  static String? _firstFile(List<String> candidates) {
    for (final candidate in candidates) {
      if (candidate.isEmpty) continue;
      if (File(candidate).existsSync()) return candidate;
    }
    return null;
  }

  static Future<String?> _which(List<String> names) async {
    for (final name in names) {
      try {
        final result = await Process.run(Platform.isWindows ? 'where' : 'which', [name]);
        if (result.exitCode != 0) continue;
        final first = const LineSplitter()
            .convert(result.stdout as String)
            .map((line) => line.trim())
            .firstWhere((line) => line.isNotEmpty, orElse: () => '');
        if (first.isNotEmpty) return first;
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  /// 有限深度搜索：Linux 上通过 apm 转制的安装路径层级较深
  /// （如 `/var/lib/apm/apm/files/ace-env/var/lib/apm/<pkg>/files/core/opt/workbuddy/workbuddy`）。
  static Future<String?> _searchExecutable(List<String> roots, String name, {int maxDepth = 14}) async {
    for (final root in roots) {
      final dir = Directory(root);
      if (!dir.existsSync()) continue;
      final found = await _walk(dir, name, maxDepth);
      if (found != null) return found;
    }
    return null;
  }

  static Future<String?> _walk(Directory dir, String name, int depth) async {
    if (depth < 0) return null;
    List<FileSystemEntity> entries;
    try {
      entries = await dir.list(followLinks: false).toList();
    } catch (_) {
      return null;
    }
    final directories = <Directory>[];
    for (final entry in entries) {
      if (entry is File && p.basename(entry.path) == name && !entry.path.endsWith('.sh')) {
        return entry.path;
      }
      if (entry is Directory) directories.add(entry);
    }
    for (final child in directories) {
      final found = await _walk(child, name, depth - 1);
      if (found != null) return found;
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // 进程
  // ---------------------------------------------------------------------------

  /// 客户端可执行文件的特征：Windows 是镜像名，其它平台是命令行里的路径片段。
  static List<String> _processMatchers(PlatformKind provider) {
    if (Platform.isWindows) {
      return switch (provider) {
        PlatformKind.trae => ['Trae CN.exe', 'Trae.exe'],
        PlatformKind.codebuddy => ['CodeBuddy CN.exe', 'CodeBuddy.exe'],
        PlatformKind.workbuddy => ['WorkBuddy.exe'],
        PlatformKind.codearts => ['CodeArts Agent.exe', 'codearts-agent.exe'],
      };
    }
    if (Platform.isMacOS) {
      return switch (provider) {
        PlatformKind.trae => ['Trae CN.app/Contents/MacOS', 'Trae.app/Contents/MacOS'],
        PlatformKind.codebuddy => ['CodeBuddy CN.app/Contents/MacOS', 'CodeBuddy.app/Contents/MacOS'],
        PlatformKind.workbuddy => ['WorkBuddy.app/Contents/MacOS'],
        PlatformKind.codearts => ['CodeArts Agent.app/Contents/MacOS'],
      };
    }
    // Linux 上 CodeBuddy 的主程序是 `/usr/share/buddycn/buddycn`。
    return switch (provider) {
      PlatformKind.trae => ['/trae-cn', 'trae-cn/trae-cn', '/opt/trae/trae'],
      PlatformKind.codebuddy => ['/buddycn', 'buddycn/buddycn'],
      PlatformKind.workbuddy => ['/workbuddy', 'workbuddy/workbuddy'],
      PlatformKind.codearts => ['/codearts-agent', 'codearts-agent/codearts-agent'],
    };
  }

  /// Windows 结束进程只认镜像名（taskkill /IM）。
  static List<String> _imageNames(PlatformKind provider) => switch (provider) {
        PlatformKind.trae => ['Trae CN.exe', 'Trae.exe'],
        PlatformKind.codebuddy => ['CodeBuddy CN.exe', 'CodeBuddy.exe'],
        PlatformKind.workbuddy => ['WorkBuddy.exe'],
        PlatformKind.codearts => ['CodeArts Agent.exe', 'codearts-agent.exe'],
      };

  /// Electron 的 renderer / gpu / utility / crashpad 都是同一个 exe，
  /// 但它们不持有会话库、退出时也不回写，不能算「客户端还开着」。
  static bool _isHelperCommand(String command) {
    final lower = command.toLowerCase();
    return lower.contains('--type=') ||
        lower.contains('--utility-sub-type=') ||
        lower.contains('--crashpad') ||
        lower.contains('--database=');
  }

  /// 列出进程（pid / 父 pid / 进程名 + 命令行）。Windows 走 WMI，其它平台走 `ps`。
  static Future<List<({int pid, int ppid, String command})>>
  _processList() async {
    final result = <({int pid, int ppid, String command})>[];
    if (Platform.isWindows) {
      // 不按镜像名过滤：客户端变体多（Trae CN / TRAE SOLO / 重命名），
      // 统一取「进程名 + 命令行」再由 Dart 侧匹配。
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
            final parent = int.tryParse(line.substring(first + 1, second).trim());
            if (id == null) continue;
            result.add((
              pid: id,
              ppid: parent ?? 0,
              command: line.substring(second + 1),
            ));
          }
        }
      } catch (_) {
        // PowerShell 不可用时返回空列表，退化成「没有在运行」。
      }
      return result;
    }

    try {
      final run = await Process.run(
        'ps',
        ['-axo', 'pid=,ppid=,command='],
      ).timeout(const Duration(seconds: 5));
      if (run.exitCode != 0) return result;
      for (final line in const LineSplitter().convert(run.stdout as String)) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        final parts = trimmed.split(RegExp(r'\s+'));
        if (parts.length < 3) continue;
        final id = int.tryParse(parts[0]);
        if (id == null) continue;
        result.add((
          pid: id,
          ppid: int.tryParse(parts[1]) ?? 0,
          command: trimmed.substring(
            trimmed.indexOf(parts[2], parts[0].length + parts[1].length),
          ),
        ));
      }
    } catch (_) {
      // 忽略：拿不到进程列表就当作没有运行。
    }
    return result;
  }

  /// 正在运行的客户端**主进程**。
  ///
  /// 客户端会派生出大量同名子进程（renderer、sandbox、daemon、crashpad…），
  /// 它们既不持有会话库、退出时也不回写，把「主进程还活着吗」当成判断依据：
  /// 匹配到的进程里，父进程不在匹配集合中的那个就是主进程。
  static Future<List<int>> runningPids(PlatformKind provider) async {
    final matchers = _processMatchers(provider)
        .map((matcher) => matcher.toLowerCase())
        .toList();
    final processes = await _processList();
    final matched = <int>{
      for (final process in processes)
        if (process.pid != pid &&
            matchers.any(process.command.toLowerCase().contains) &&
            !_isHelperCommand(process.command))
          process.pid,
    };
    if (matched.isEmpty) return const [];

    final roots = <int>[
      for (final process in processes)
        if (matched.contains(process.pid) && !matched.contains(process.ppid))
          process.pid,
    ];
    return roots.isEmpty ? matched.toList() : roots;
  }

  /// 只判断进程是否还活着：Linux 直接看 `/proc`，避免每次轮询都 spawn `pgrep`。
  static bool _alive(int pid) {
    if (Platform.isLinux) return File('/proc/$pid/stat').existsSync();
    if (Platform.isMacOS) {
      try {
        return Process.runSync('kill', ['-0', '$pid']).exitCode == 0;
      } catch (_) {
        return false;
      }
    }
    return true; // Windows 由 runningPids 统一判断
  }

  /// Electron 的子进程（renderer / zygote / gpu / utility）都带 `--type=`。
  /// 真正会在退出时回写 storage.json 的是主进程，等它退出即可，不必等整棵树。
  static bool _isMainProcess(int pid) {
    if (!Platform.isLinux) return true;
    try {
      final cmdline = String.fromCharCodes(File('/proc/$pid/cmdline').readAsBytesSync());
      return !cmdline.contains('--type=');
    } catch (_) {
      return true;
    }
  }

  static Future<List<int>> _waitLocal(List<int> pids, Duration limit) async {
    final deadline = DateTime.now().add(limit);
    var left = pids.where(_alive).toList();
    while (left.isNotEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 80));
      left = left.where(_alive).toList();
    }
    return left;
  }

  /// 完全退出客户端；返回仍在运行的主进程 PID（空表示已退出，可以安全写入）。
  static Future<List<int>> stop(PlatformKind provider) async {
    final initial = await runningPids(provider);
    if (initial.isEmpty) return const [];

    if (Platform.isWindows) {
      for (final image in _imageNames(provider)) {
        try {
          await Process.run('taskkill', ['/IM', image, '/T', '/F']);
        } catch (_) {
          continue;
        }
      }
      final deadline = DateTime.now().add(const Duration(seconds: 6));
      while (DateTime.now().isBefore(deadline)) {
        final left = await runningPids(provider);
        if (left.isEmpty) return const [];
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      return await runningPids(provider);
    }

    final mains = initial.where(_isMainProcess).toList();
    final targets = mains.isEmpty ? initial : mains;

    for (final pid in initial) {
      try {
        Process.killPid(pid, ProcessSignal.sigterm);
      } catch (_) {
        continue;
      }
    }
    if ((await _waitLocal(targets, const Duration(milliseconds: 2500))).isEmpty) return const [];

    for (final pid in initial) {
      try {
        Process.killPid(pid, ProcessSignal.sigkill);
      } catch (_) {
        continue;
      }
    }
    return _waitLocal(mains.isEmpty ? initial : mains, const Duration(milliseconds: 1200));
  }

  /// 以脱离方式启动客户端，不继承本进程的生命周期。
  static Future<void> launch(String executable) async {
    if (Platform.isMacOS) {
      final match = RegExp(r'^(.*\.app)/Contents/MacOS/').firstMatch(executable);
      if (match != null) {
        await Process.start('open', ['-a', match.group(1)!], mode: ProcessStartMode.detached);
        return;
      }
    }
    await Process.start(executable, const [], mode: ProcessStartMode.detached, workingDirectory: p.dirname(executable));
  }

  // ---------------------------------------------------------------------------
  // 文件
  // ---------------------------------------------------------------------------

  /// 原子写入：同目录临时文件 + rename，并保留原文件权限位。
  static void writeAtomic(String target, String content) {
    final file = File(target);
    var mode = 0x180; // 0o600
    try {
      mode = file.statSync().mode & 0x1FF;
    } catch (_) {
      // 文件尚不存在
    }
    final tmp = File('$target.tmp-$pid');
    tmp.writeAsStringSync(content, flush: true);
    if (!Platform.isWindows) {
      try {
        Process.runSync('chmod', [mode.toRadixString(8), tmp.path]);
      } catch (_) {
        // 忽略：部分文件系统不支持权限位
      }
    }
    tmp.renameSync(target);
  }

  /// 备份登录态文件，返回备份路径。
  static String backup(String target) {
    final now = DateTime.now().toUtc();
    String two(int value) => value.toString().padLeft(2, '0');
    final stamp = '${now.year}${two(now.month)}${two(now.day)}-'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}';
    final path = '$target.bak-$stamp';
    File(target).copySync(path);
    return path;
  }
}
