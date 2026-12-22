import 'dart:async';
import 'dart:io';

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

  Timer? _debounceTimer;
  Timer? _periodicTimer;
  bool _running = false;
  DateTime? _lastRunAt;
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
        await _selectFallback(proxiesAction, targetGroup.name, fallbackProxy, 'all WARP unreachable');
        return;
      }

      for (final candidate in reachable.take(3)) {
        await proxiesAction.changeProxy(
          groupName: targetGroup.name,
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
          return;
        }
      }

      await _selectFallback(proxiesAction, targetGroup.name, fallbackProxy, 'no WARP >= $minSpeedMBps MB/s');
    } catch (e) {
      commonPrint.log('[WarpOptimizer] error: $e', logLevel: LogLevel.warning);
    } finally {
      _running = false;
    }
  }
  Future<void> _selectFallback(
    ProxiesAction proxiesAction,
    String groupName,
    String? fallbackProxy,
    String reason,
  ) async {
    if (fallbackProxy == null) return;
    await proxiesAction.changeProxy(groupName: groupName, proxyName: fallbackProxy);
    _lastSelected = fallbackProxy;
    commonPrint.log('[WarpOptimizer] $reason -> $fallbackProxy', logLevel: LogLevel.info);
  }

  Group? _findTargetGroup(List<Group> groups) {
    final exact = groups.getGroup('🎬 YouTube 出口');
    if (exact != null && exact.type == GroupType.Selector) return exact;
    for (final g in groups) {
      if (g.type == GroupType.Selector &&
          (g.name.toLowerCase().contains('youtube') || g.name.toLowerCase().contains('warp'))) {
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
      if (!p.name.toUpperCase().contains('WARP') && !p.name.contains('省流') && p.name != 'DIRECT') {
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
