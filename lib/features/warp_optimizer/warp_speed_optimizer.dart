import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class WarpSpeedOptimizer {
  WarpSpeedOptimizer._();
  static final WarpSpeedOptimizer instance = WarpSpeedOptimizer._();

  static const double minSpeedMBps = 2.0;
  static const int probeBytes = 4 * 1024 * 1024;
  static const Duration delayTimeout = Duration(milliseconds: 3500);
  static const Duration probeTimeout = Duration(seconds: 7);
  static const Duration periodicInterval = Duration(minutes: 15);
  static const Duration rescanCooldown = Duration(minutes: 30);

  // Ported from Lumina (xehn/pools.go & xehn/warp.go):
  // 14 Cloudflare WARP IPv4 /24 pools (8.x edge pools prioritized for Shanghai).
  static const List<String> _priorityPoolsV4 = [
    '8.35.211',
    '8.34.70',
    '8.34.146',
    '8.39.125',
    '8.39.204',
    '8.39.214',
    '8.47.69',
    '8.6.112',
  ];

  static const List<String> _secondaryPoolsV4 = [
    '188.114.96',
    '188.114.97',
    '188.114.98',
    '188.114.99',
    '162.159.192',
    '162.159.195',
  ];

  static const List<int> _primaryWarpPorts = [2408, 500, 1701, 4500];

  // Lumina default AmneziaWG 1.5 iCloud CPS mimicry packet (xehn/warp.go).
  static const String _awgDefaultI1 =
      '<r 2><b 0x858000010001000000000669636c6f756403636f6d0000010001c00c000100010000105a00044d583737>';

  // Verified low-latency Shanghai edge seed from Lumina state.
  static const ({String ip, int port}) _seedEndpoint = (
    ip: '8.35.211.202',
    port: 2408,
  );

  final Random _rng = Random();
  Timer? _debounceTimer;
  Timer? _periodicTimer;
  bool _running = false;
  DateTime? _lastRunAt;
  DateTime? _lastRescanAt;
  String? _lastSelected;

  String? get lastSelected => _lastSelected;

  void startPeriodic(WidgetRef ref) {
    _periodicTimer?.cancel();
    _periodicTimer = Timer.periodic(periodicInterval, (_) {
      schedule(ref, reason: 'periodic', delay: Duration.zero);
    });
  }

  void schedule(
    WidgetRef ref, {
    required String reason,
    Duration delay = const Duration(seconds: 4),
    bool force = false,
  }) {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(delay, () {
      unawaited(runOnce(ref, reason: reason, force: force));
    });
  }

  Future<void> runOnce(
    WidgetRef ref, {
    required String reason,
    bool force = false,
  }) async {
    if (_running) return;
    if (!force &&
        reason == 'periodic' &&
        _lastRunAt != null &&
        DateTime.now().difference(_lastRunAt!) < const Duration(minutes: 5)) {
      return;
    }
    if (!ref.read(isStartProvider)) return;

    final groups = ref.read(groupsProvider);
    final targetGroup = _findTargetGroup(groups);
    if (targetGroup == null) return;

    final warpCandidates = _collectWarpCandidates(targetGroup);
    if (warpCandidates.isEmpty) return;

    final fallbackProxy = _findFallbackProxy(targetGroup);
    _running = true;
    _lastRunAt = DateTime.now();

    try {
      if (await _tryPickFastWarp(ref, targetGroup.name, warpCandidates)) {
        return;
      }

      final canRescan =
          force ||
          _lastRescanAt == null ||
          DateTime.now().difference(_lastRescanAt!) >= rescanCooldown;
      if (canRescan) {
        _lastRescanAt = DateTime.now();
        for (var round = 0; round < 2; round++) {
          final patched = await _rotateWarpEndpointsInProfile(
            ref,
            warpCandidates.length,
            useSeedFirst: round == 0,
          );
          if (!patched) break;

          await Future<void>.delayed(const Duration(seconds: 2));
          if (!ref.read(isStartProvider)) return;

          if (await _tryPickFastWarp(ref, targetGroup.name, warpCandidates)) {
            return;
          }
        }
      }

      final proxiesAction = ref.read(proxiesActionProvider.notifier);
      await _selectFallback(
        proxiesAction,
        targetGroup.name,
        fallbackProxy,
        'no WARP >= $minSpeedMBps MB/s after pool scan',
      );
    } catch (e) {
      commonPrint.log('[WarpOptimizer] error: $e', logLevel: LogLevel.warning);
    } finally {
      _running = false;
    }
  }

  Future<bool> _tryPickFastWarp(
    WidgetRef ref,
    String groupName,
    List<String> warpCandidates,
  ) async {
    final coreApi = ref.read(coreHandlerProvider).api;
    final proxiesAction = ref.read(proxiesActionProvider.notifier);
    final clashConfig = ref.read(patchClashConfigProvider);
    final mixedPort = clashConfig.mixedPort;
    final delayTestUrl = clashConfig.testUrl;

    final delayResults = await Future.wait(
      warpCandidates.map((name) async {
        try {
          final res = await coreApi.testDelay(
            name,
            url: delayTestUrl,
            timeout: delayTimeout.inMilliseconds,
          );
          return (name: name, delay: res.value);
        } catch (_) {
          return (name: name, delay: -1);
        }
      }),
    );

    final reachable = delayResults.where((e) => e.delay > 0).toList()
      ..sort((a, b) => a.delay.compareTo(b.delay));

    if (reachable.isEmpty) {
      commonPrint.log(
        '[WarpOptimizer] all ${warpCandidates.length} WARP nodes timed out',
        logLevel: LogLevel.info,
      );
      return false;
    }

    for (final candidate in reachable.take(3)) {
      await proxiesAction.changeProxy(
        groupName: groupName,
        proxyName: candidate.name,
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));

      final speedMBps = await _measureSpeedMBps(mixedPort);
      commonPrint.log(
        '[WarpOptimizer] ${candidate.name}: ${candidate.delay}ms, ${speedMBps.toStringAsFixed(2)} MB/s',
        logLevel: LogLevel.info,
      );
      if (speedMBps >= minSpeedMBps) {
        _lastSelected = candidate.name;
        return true;
      }
    }
    return false;
  }

  List<({String ip, int port})> _sampleEndpoints(
    int count, {
    required bool useSeedFirst,
  }) {
    final picked = <({String ip, int port})>[];
    if (useSeedFirst && count > 0) {
      picked.add(_seedEndpoint);
    }
    while (picked.length < count) {
      final usePriority = picked.length < 2 || _rng.nextBool();
      final poolList = usePriority ? _priorityPoolsV4 : _secondaryPoolsV4;
      final prefix = poolList[_rng.nextInt(poolList.length)];
      final host = 1 + _rng.nextInt(254);
      final port = _primaryWarpPorts[_rng.nextInt(_primaryWarpPorts.length)];
      picked.add((ip: '$prefix.$host', port: port));
    }
    return picked;
  }

  Future<bool> _rotateWarpEndpointsInProfile(
    WidgetRef ref,
    int warpCount, {
    required bool useSeedFirst,
  }) async {
    final profileId = ref.read(currentProfileIdProvider);
    if (profileId == null) return false;
    final profilePath = await appPath.getProfilePath(profileId.toString());
    final file = File(profilePath);
    if (!file.existsSync()) return false;

    final raw = await file.readAsString();
    final endpoints = _sampleEndpoints(warpCount, useSeedFirst: useSeedFirst);
    final updated = _patchWarpBlocksInYaml(raw, endpoints);
    if (updated == null || updated == raw) return false;

    await file.writeAsString(updated);
    commonPrint.log(
      '[WarpOptimizer] rotated WARP endpoints -> ${endpoints.map((e) => '${e.ip}:${e.port}').join(', ')}',
      logLevel: LogLevel.info,
    );
    return ref
        .read(setupActionProvider.notifier)
        .applyProfile(silence: true, force: true);
  }

  String? _patchWarpBlocksInYaml(
    String yaml,
    List<({String ip, int port})> endpoints,
  ) {
    final lines = yaml.split('\n');
    final out = <String>[];
    var epIdx = 0;
    var inWarpBlock = false;
    var inAwgBlock = false;
    var sawAwg = false;
    var sawI1 = false;
    var blockIndent = '    ';

    void flushMissingAwg() {
      if (!inWarpBlock) return;
      if (inAwgBlock && !sawI1) {
        out.add('$blockIndent  i1: "$_awgDefaultI1"');
      } else if (!sawAwg) {
        out.add('${blockIndent}amnezia-wg-option:');
        out.add('$blockIndent  jc: 6');
        out.add('$blockIndent  jmin: 10');
        out.add('$blockIndent  jmax: 50');
        out.add('$blockIndent  s1: 0');
        out.add('$blockIndent  s2: 0');
        out.add('$blockIndent  h1: 1');
        out.add('$blockIndent  h2: 2');
        out.add('$blockIndent  h3: 3');
        out.add('$blockIndent  h4: 4');
        out.add('$blockIndent  i1: "$_awgDefaultI1"');
      }
      inWarpBlock = false;
      inAwgBlock = false;
      sawAwg = false;
      sawI1 = false;
    }

    final warpHeaderRe = RegExp(
      r'''^(\s*)-\s+name:\s*["']?WARP''',
      caseSensitive: false,
    );
    final nextItemRe = RegExp(r'^(\s*)-\s+name:');
    final topKeyRe = RegExp(r'^[a-zA-Z0-9_-]+:');

    for (final rawLine in lines) {
      final line = rawLine.endsWith('\r')
          ? rawLine.substring(0, rawLine.length - 1)
          : rawLine;
      final trimmed = line.trim();

      if (warpHeaderRe.hasMatch(line)) {
        flushMissingAwg();
        if (epIdx < endpoints.length) {
          inWarpBlock = true;
          inAwgBlock = false;
          sawAwg = false;
          sawI1 = false;
          final leading = warpHeaderRe.firstMatch(line)!.group(1) ?? '  ';
          blockIndent = '$leading  ';
        }
        out.add(line);
        continue;
      }

      if (inWarpBlock &&
          (nextItemRe.hasMatch(line) || topKeyRe.hasMatch(line))) {
        flushMissingAwg();
        epIdx++;
      }

      if (inWarpBlock && epIdx < endpoints.length) {
        final ep = endpoints[epIdx];
        if (trimmed.startsWith('server:')) {
          out.add('${blockIndent}server: ${ep.ip}');
          continue;
        }
        if (trimmed.startsWith('port:')) {
          out.add('${blockIndent}port: ${ep.port}');
          continue;
        }
        if (trimmed.startsWith('amnezia-wg-option:')) {
          inAwgBlock = true;
          sawAwg = true;
          out.add(line);
          continue;
        }
        if (inAwgBlock) {
          if (trimmed.startsWith('jc:')) {
            out.add('$blockIndent  jc: 6');
            continue;
          }
          if (trimmed.startsWith('jmin:')) {
            out.add('$blockIndent  jmin: 10');
            continue;
          }
          if (trimmed.startsWith('jmax:')) {
            out.add('$blockIndent  jmax: 50');
            continue;
          }
          if (trimmed.startsWith('i1:')) {
            sawI1 = true;
            out.add('$blockIndent  i1: "$_awgDefaultI1"');
            continue;
          }
          if (trimmed.isNotEmpty && !line.startsWith('$blockIndent  ')) {
            if (!sawI1) {
              out.add('$blockIndent  i1: "$_awgDefaultI1"');
              sawI1 = true;
            }
            inAwgBlock = false;
          }
        }
      }

      out.add(line);
    }

    flushMissingAwg();
    if (epIdx == 0 && !yaml.toUpperCase().contains('WARP')) return null;
    return out.join('\n');
  }

  Future<void> _selectFallback(
    ProxiesAction proxiesAction,
    String groupName,
    String? fallbackProxy,
    String reason,
  ) async {
    if (fallbackProxy == null) return;
    await proxiesAction.changeProxy(
      groupName: groupName,
      proxyName: fallbackProxy,
    );
    _lastSelected = fallbackProxy;
    commonPrint.log(
      '[WarpOptimizer] $reason -> $fallbackProxy',
      logLevel: LogLevel.info,
    );
  }

  Group? _findTargetGroup(List<Group> groups) {
    final exact = groups.getGroup('🎬 YouTube 出口');
    if (exact != null && exact.type == GroupType.Selector) return exact;
    for (final g in groups) {
      if (g.type == GroupType.Selector &&
          (g.name.toLowerCase().contains('youtube') ||
              g.name.toLowerCase().contains('warp'))) {
        return g;
      }
    }
    return null;
  }

  List<String> _collectWarpCandidates(Group targetGroup) {
    final seen = <String>{};
    return [
      for (final p in targetGroup.all)
        if (p.name.toUpperCase().startsWith('WARP') && seen.add(p.name)) p.name,
    ];
  }

  String? _findFallbackProxy(Group targetGroup) {
    const preferred = ['NoSLA-HY2-443', 'NoSLA-REALITY-443', '🚀 节点选择'];
    final names = targetGroup.all.map((p) => p.name).toSet();
    for (final p in preferred) {
      if (names.contains(p)) return p;
    }
    for (final p in targetGroup.all) {
      if (!p.name.toUpperCase().contains('WARP') &&
          !p.name.contains('省流') &&
          p.name != 'DIRECT') {
        return p.name;
      }
    }
    return null;
  }

  Future<double> _measureSpeedMBps(int mixedPort) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    client.findProxy = (_) => 'PROXY 127.0.0.1:$mixedPort';
    try {
      final uri = Uri(
        scheme: 'https',
        host: 'speed.cloudflare.com',
        path: '/__down',
        queryParameters: {'bytes': '$probeBytes'},
      );
      final sw = Stopwatch()..start();
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 4));
      final resp = await req.close().timeout(const Duration(seconds: 4));
      if (resp.statusCode != 200) return 0.0;
      var totalBytes = 0;
      await for (final chunk in resp.timeout(probeTimeout)) {
        totalBytes += chunk.length;
      }
      sw.stop();
      if (totalBytes < 512 * 1024 || sw.elapsedMilliseconds <= 0) return 0.0;
      return (totalBytes / (1024 * 1024)) / (sw.elapsedMilliseconds / 1000.0);
    } catch (_) {
      return 0.0;
    } finally {
      client.close(force: true);
    }
  }

  void dispose() {
    _debounceTimer?.cancel();
    _periodicTimer?.cancel();
  }
}
