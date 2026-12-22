import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:prism_ui/banner.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class _AwgPreset {
  const _AwgPreset({
    required this.name,
    required this.jc,
    required this.jmin,
    required this.jmax,
    required this.i1,
  });

  final String name;
  final int jc;
  final int jmin;
  final int jmax;
  final String i1;
}

class _WarpProbeResult {
  const _WarpProbeResult({
    required this.name,
    required this.endpoint,
    required this.delayMs,
    required this.speedMBps,
    required this.colo,
  });

  final String name;
  final String endpoint;
  final int delayMs;
  final double speedMBps;
  final String colo;
}

class WarpSpeedOptimizer {
  WarpSpeedOptimizer._();
  static final WarpSpeedOptimizer instance = WarpSpeedOptimizer._();

  // Ported from Lumina Android (xehn-android/engine/warp/endpoint_speed.go & speedprobe.go):
  // - Floor: >= 2.0 MB/s (16 Mbps); otherwise scan pools or fallback to VPS.
  // - Early stop: >= 3.0 MB/s AND APAC low-latency tier (avoids prolonged probing on startup).
  // - 2 concurrent streams, 500ms warmup, 1500ms window with 250ms ticks (minimal bufferbloat).
  static const double minSpeedMBps = 2.0;
  static const double goodEnoughMBps = 3.0;
  static const double plentySpeedMBps = 5.0;
  static const int lowLatencyRttMs = 120;
  static const int apacMaxRttMs = 145;
  static const int targetTunMtu = 1280;
  static const String targetCongestion = 'bbr';

  static const int _speedStreams = 2;
  static const int _streamRequestBytes = 16 * 1024 * 1024;
  static const Duration _warmupDuration = Duration(milliseconds: 500);
  static const Duration _sampleWindow = Duration(milliseconds: 1500);
  static const Duration _sampleTick = Duration(milliseconds: 250);
  static const Duration delayTimeout = Duration(milliseconds: 3800);
  static const Duration periodicInterval = Duration(minutes: 15);
  static const Duration rescanCooldown = Duration(minutes: 20);
  static const Duration _endpointCooldownTtl = Duration(minutes: 30);
  static const Duration _verifiedCacheTtl = Duration(minutes: 10);
  static const Duration _minRunGap = Duration(seconds: 25);

  // Ported from Lumina Android (xehn-android/engine/warp/pools.go):
  // 18 Cloudflare WARP IPv4 /24 pools ordered by CN -> APAC (SIN/HKG/NRT) hit rate.
  static const List<String> _priorityPoolsV4 = [
    '8.39.125',
    '8.35.211',
    '162.159.199',
    '162.159.193',
    '162.159.197',
    '8.6.112',
    '8.39.204',
    '8.34.70',
    '8.34.146',
    '8.39.214',
    '8.47.69',
  ];

  static const List<String> _secondaryPoolsV4 = [
    '162.159.192',
    '162.159.195',
    '162.159.198',
    '188.114.96',
    '188.114.97',
    '188.114.98',
    '188.114.99',
  ];

  // High-pass Cloudflare WARP UDP ports weighted heavily toward 2408 (avoids carrier-dropped IPsec 500/1701/4500 on 4G/5G).
  static const List<int> _probePorts = [
    2408,
    2408,
    2408,
    2408,
    854,
    859,
    939,
    1018,
    2371,
  ];

  // APAC Cloudflare edge IATA codes (xehn-android/engine/warp/endpoint_speed.go).
  static const Set<String> _apacColos = {
    'HKG',
    'SIN',
    'NRT',
    'KIX',
    'TPE',
    'ICN',
    'MFM',
    'KHH',
    'FUK',
    'OKA',
    'KUL',
    'BKK',
    'MNL',
    'SGN',
    'HAN',
  };

  // Ported from Lumina Android (xehn-android/engine/warp/warp.go):
  // 3 rotatable Cloudflare-compatible AmneziaWG presets (DNS / QUIC / pure junk).
  static const List<_AwgPreset> _awgPresets = [
    _AwgPreset(
      name: 'dns',
      jc: 3,
      jmin: 8,
      jmax: 32,
      i1: '<r 2><b 0x858000010001000000000669636c6f756403636f6d0000010001c00c000100010000105a00044d583737>',
    ),
    _AwgPreset(
      name: 'quic',
      jc: 3,
      jmin: 12,
      jmax: 48,
      i1: '<b 0xc00000000108><r 8><b 0x00><r 16>',
    ),
    _AwgPreset(name: 'junk', jc: 3, jmin: 16, jmax: 64, i1: ''),
  ];

  static const List<({String ip, int port})> _seedEndpoints = [
    (ip: '8.35.211.202', port: 2408),
    (ip: '8.39.125.1', port: 2408),
    (ip: '162.159.193.107', port: 2408),
  ];

  final Random _rng = Random();
  final Map<String, DateTime> _endpointCooldown = {};
  Timer? _debounceTimer;
  Timer? _periodicTimer;
  bool _running = false;
  bool _appResumed = true;
  int _awgPresetIndex = 0;
  DateTime? _lastRunAt;
  DateTime? _lastRescanAt;
  DateTime? _suppressNetworkUntil;
  DateTime? _lastVerifiedAt;
  String? _lastVerifiedEndpoint;
  double _lastVerifiedSpeedMBps = 0;
  String _lastVerifiedColo = '';
  String? _lastSelected;
  String? _lastStatusSummary;
  ({String text, BannerLevel level})? _pendingBanner;
  WidgetRef? _lastRef;

  String? get lastSelected => _lastSelected;
  String? get lastStatusSummary => _lastStatusSummary;

  void setAppResumed(bool resumed) {
    _appResumed = resumed;
    if (resumed) {
      flushPendingBanner();
    }
  }

  void flushPendingBanner() {
    final pending = _pendingBanner;
    if (pending == null) return;
    _pendingBanner = null;
    _showBannerNow(pending.text, level: pending.level);
  }

  void _notify(
    String text, {
    BannerLevel level = BannerLevel.info,
    bool cacheForResume = true,
  }) {
    _lastStatusSummary = text;
    commonPrint.log('[WarpOptimizer] $text', logLevel: LogLevel.info);
    if (_appResumed) {
      _pendingBanner = null;
      _showBannerNow(text, level: level);
    } else if (cacheForResume) {
      _pendingBanner = (text: text, level: level);
    }
  }

  void _showBannerNow(String text, {BannerLevel level = BannerLevel.info}) {
    try {
      final ref = _lastRef;
      dialogs.showBanner(
        text,
        level: level,
        onTap: ref == null
            ? null
            : () {
                schedule(
                  ref,
                  reason: 'manual',
                  delay: Duration.zero,
                  force: true,
                );
              },
      );
    } catch (_) {
      // Ignore if navigator overlay is not mounted yet.
    }
  }

  void startPeriodic(WidgetRef ref) {
    _lastRef = ref;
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
    _lastRef = ref;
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
    _lastRef = ref;
    if (_running) return;
    final now = DateTime.now();
    if (reason == 'network-change' &&
        _suppressNetworkUntil != null &&
        now.isBefore(_suppressNetworkUntil!)) {
      return;
    }
    if (reason != 'manual' &&
        _lastRunAt != null &&
        now.difference(_lastRunAt!) < _minRunGap) {
      return;
    }
    if (!force &&
        reason == 'periodic' &&
        _lastRunAt != null &&
        now.difference(_lastRunAt!) < const Duration(minutes: 5)) {
      return;
    }
    if (!ref.read(isStartProvider)) return;

    final groups = ref.read(groupsProvider);
    final targetGroup = _findTargetGroup(groups);
    if (targetGroup == null) return;

    final warpCandidates = _collectWarpCandidates(targetGroup);
    if (warpCandidates.isEmpty) return;

    if (reason == 'network-change') {
      // Different carrier/Wi-Fi uplink has completely different anycast routing and UDP QoS:
      // clear previous network's cooldowns, cached verification, and reset AWG preset back to 'dns'.
      _endpointCooldown.clear();
      _lastVerifiedAt = null;
      _lastVerifiedEndpoint = null;
      _lastVerifiedSpeedMBps = 0;
      _lastVerifiedColo = '';
      _awgPresetIndex = 0;
    }

    final fallbackProxy = _findFallbackProxy(targetGroup);
    _running = true;
    _lastRunAt = now;

    try {
      if (reason == 'manual') {
        _notify('正在优选 WARP 节点…', cacheForResume: false);
      }

      // 1. Align TUN MTU=1280 + BBR on both Android VpnService and Desktop TUN.
      final tunUpdated = await _ensureTunOptimized(ref);

      // 2. Harden active profile YAML idempotently (WARP BBR/MTU/DNS/AWG).
      //    If user attached an Extend Script, only patch WARP proxy blocks so script rules stay untouched.
      final profileHardened = await _ensureProfileHardened(ref);
      if (tunUpdated || profileHardened) {
        _suppressNetworkUntil = DateTime.now().add(const Duration(seconds: 25));
        _notify('已自动对齐传输栈：TUN MTU $targetTunMtu + BBR', cacheForResume: false);
        await Future<void>.delayed(const Duration(seconds: 2));
        if (!ref.read(isStartProvider)) return;
      }

      // 2.5 Verify local mixedPort is actually accepting connections before speed testing
      //     (prevents false 0.00 MB/s fallback while Android first-run VPN permission dialog is pending).
      final mixedPort = ref.read(patchClashConfigProvider).mixedPort;
      if (!await _isLocalProxyReady(mixedPort)) {
        commonPrint.log(
          '[WarpOptimizer] local proxy port $mixedPort not ready yet; skipping probe',
          logLevel: LogLevel.info,
        );
        return;
      }

      // 3. Probe existing WARP candidates safely (testDelay BEFORE switching live group).
      final firstPick = await _probeAndPickBestWarp(
        ref,
        targetGroup,
        warpCandidates,
        forceSpeedTest: reason == 'manual',
      );
      if (firstPick != null) {
        _lastSelected = firstPick.name;
        _lastVerifiedAt = DateTime.now();
        _lastVerifiedEndpoint = firstPick.endpoint;
        _lastVerifiedSpeedMBps = firstPick.speedMBps;
        _lastVerifiedColo = firstPick.colo;
        _suppressNetworkUntil = DateTime.now().add(const Duration(seconds: 20));
        _notify(
          _formatSelectedBanner(targetGroup.name, firstPick),
          level: BannerLevel.success,
        );
        return;
      }

      // 4. Rotate through Lumina Android 18 APAC-first /24 pools + AWG presets.
      //    Always start Round 0 on 'dns' preset (highest pass rate on both Telecom Wi-Fi and Unicom 4G);
      //    if all rounds fail, reset back to 'dns' + proven seeds so switching back to Wi-Fi recovers immediately.
      final canRescan =
          force ||
          _lastRescanAt == null ||
          DateTime.now().difference(_lastRescanAt!) >= rescanCooldown;
      if (canRescan) {
        _lastRescanAt = DateTime.now();
        _awgPresetIndex = 0;
        for (var round = 0; round < 2; round++) {
          final preset =
              _awgPresets[round == 0
                  ? 0
                  : 2]; // Round 0: dns (iCloud I1), Round 1: pure junk (no I1)
          _notify(
            '当前 WARP 不达标，正在切换亚太优选池 (${round + 1}/2 · ${preset.name})…',
            cacheForResume: false,
          );
          final patched = await _rotateWarpEndpointsInProfile(
            ref,
            warpCandidates.length,
            useSeedFirst: round == 0,
            preset: preset,
          );
          if (!patched) break;

          await Future<void>.delayed(const Duration(seconds: 2));
          if (!ref.read(isStartProvider)) return;

          final pick = await _probeAndPickBestWarp(
            ref,
            targetGroup,
            warpCandidates,
            forceSpeedTest: true,
          );
          if (pick != null) {
            _lastSelected = pick.name;
            _lastVerifiedAt = DateTime.now();
            _lastVerifiedEndpoint = pick.endpoint;
            _lastVerifiedSpeedMBps = pick.speedMBps;
            _lastVerifiedColo = pick.colo;
            _suppressNetworkUntil = DateTime.now().add(
              const Duration(seconds: 20),
            );
            _notify(
              _formatSelectedBanner(targetGroup.name, pick),
              level: BannerLevel.success,
            );
            return;
          }
        }
        // Reset back to 'dns' preset with proven seeds so next network switch starts clean (never stuck on junk/quic).
        _awgPresetIndex = 0;
        await _rotateWarpEndpointsInProfile(
          ref,
          warpCandidates.length,
          useSeedFirst: true,
          preset: _awgPresets[0],
        );
      }

      // 5. Fallback to VPS when no WARP meets >= 2.0 MB/s.
      final proxiesAction = ref.read(proxiesActionProvider.notifier);
      await _selectFallback(
        proxiesAction,
        targetGroup.name,
        fallbackProxy,
        'WARP 实测不足 ${minSpeedMBps.toStringAsFixed(1)} MB/s',
      );
    } catch (e) {
      commonPrint.log('[WarpOptimizer] error: $e', logLevel: LogLevel.warning);
    } finally {
      _running = false;
    }
  }

  String _formatSelectedBanner(String groupName, _WarpProbeResult pick) {
    final epPart = pick.endpoint.isNotEmpty ? pick.endpoint : pick.name;
    final coloPart = pick.colo.isNotEmpty ? ' · ${pick.colo}' : '';
    final rttPart = pick.delayMs > 0 ? '${pick.delayMs}ms · ' : '';
    return '$groupName → ${pick.name} ($epPart$coloPart) · $rttPart${pick.speedMBps.toStringAsFixed(2)} MB/s';
  }

  Future<bool> _ensureTunOptimized(WidgetRef ref) async {
    final config = ref.read(patchClashConfigProvider);
    final needTunFix =
        config.tun.mtu > targetTunMtu ||
        config.tun.congestionController != targetCongestion;
    final needOverrideFix =
        config.tunOverride.mtu > targetTunMtu ||
        config.tunOverride.congestionController != targetCongestion ||
        !config.tunOverrideKeys.contains(TunOverrideKey.mtu) ||
        !config.tunOverrideKeys.contains(TunOverrideKey.congestionController);

    if (!needTunFix && !needOverrideFix) {
      return false;
    }

    ref.read(patchClashConfigProvider.notifier).update((state) {
      final nextTun = state.tun.copyWith(
        mtu: state.tun.mtu > targetTunMtu ? targetTunMtu : state.tun.mtu,
        congestionController: targetCongestion,
      );
      final nextOverride = state.tunOverride.copyWith(
        mtu: state.tunOverride.mtu > targetTunMtu
            ? targetTunMtu
            : state.tunOverride.mtu,
        congestionController: targetCongestion,
      );
      final nextKeys = {
        ...state.tunOverrideKeys,
        TunOverrideKey.mtu,
        TunOverrideKey.congestionController,
      };
      return state.copyWith(
        tun: nextTun,
        tunOverride: nextOverride,
        tunOverrideKeys: nextKeys,
      );
    });

    commonPrint.log(
      '[WarpOptimizer] aligned TUN settings -> mtu=$targetTunMtu, cc=$targetCongestion',
      logLevel: LogLevel.info,
    );

    if (!system.isDesktop) {
      await _restartAndroidVpnIfNeeded(ref);
    } else if (ref.read(patchClashConfigProvider).tun.enable) {
      await ref
          .read(setupActionProvider.notifier)
          .applyProfile(silence: true, force: true);
    }
    return true;
  }

  Future<void> _restartAndroidVpnIfNeeded(WidgetRef ref) async {
    try {
      final view = ref.read(androidServiceViewProvider);
      final observed = view.last;
      final runId = observed?.run;
      if (observed == null ||
          !view.known ||
          !observed.settled ||
          observed.paused ||
          runId == null) {
        return;
      }
      final requested = (await ref.read(vpnOptionsProvider.future)).effective;
      final running = observed.actual?.options.effective;
      if (running != null && running != requested) {
        commonPrint.log(
          '[WarpOptimizer] restarting Android VPN to apply MTU=$targetTunMtu + BBR',
          logLevel: LogLevel.info,
        );
        await ref.read(setupActionProvider.notifier).restartVpn((
          options: requested,
          id: runId,
        ));
      }
    } catch (e) {
      commonPrint.log(
        '[WarpOptimizer] android VPN restart skipped: $e',
        logLevel: LogLevel.warning,
      );
    }
  }

  Future<bool> _ensureProfileHardened(WidgetRef ref) async {
    final profile = ref.read(currentProfileProvider);
    final profileId = profile?.id ?? ref.read(currentProfileIdProvider);
    if (profileId == null) return false;
    final profilePath = await appPath.getProfilePath(profileId.toString());
    final file = File(profilePath);
    if (!file.existsSync()) return false;

    final raw = await file.readAsString();
    final hasScript = profile?.scriptId != null;
    final updated = _hardenProfileYaml(
      raw,
      preset: _awgPresets[_awgPresetIndex],
      patchRulesAndDns: !hasScript,
    );
    if (updated == null || updated == raw) return false;

    await file.writeAsString(updated);
    commonPrint.log(
      '[WarpOptimizer] hardened profile YAML (WireGuard BBR, AWG I1${hasScript ? '' : ', YouTube rules, DNS policy'})',
      logLevel: LogLevel.info,
    );
    return ref
        .read(setupActionProvider.notifier)
        .applyProfile(silence: true, force: true);
  }

  Future<_WarpProbeResult?> _probeAndPickBestWarp(
    WidgetRef ref,
    Group targetGroup,
    List<String> warpCandidates, {
    bool forceSpeedTest = false,
  }) async {
    final groupName = targetGroup.name;
    final currentNow = targetGroup.now;
    final coreApi = ref.read(coreHandlerProvider).api;
    final proxiesAction = ref.read(proxiesActionProvider.notifier);
    final clashConfig = ref.read(patchClashConfigProvider);
    final mixedPort = clashConfig.mixedPort;
    final delayTestUrl = clashConfig.testUrl;
    final endpointMap = await _readWarpEndpointsFromProfile(ref);

    // Order: currently-selected WARP first (avoid unnecessary switch), then fresh, then cooled.
    final fresh = <String>[];
    final cooled = <String>[];
    for (final name in warpCandidates) {
      final ep = endpointMap[name] ?? '';
      if (ep.isNotEmpty && _isEndpointCooledDown(ep)) {
        cooled.add(name);
      } else {
        fresh.add(name);
      }
    }
    final ordered = [...fresh, ...cooled];
    if (currentNow != null && ordered.remove(currentNow)) {
      ordered.insert(0, currentNow);
    }

    // Phase 1: Measure delay directly by proxy name WITHOUT switching the live group.
    // This guarantees dead/timed-out WARP endpoints NEVER stall live user traffic.
    final alive = <({String name, String endpoint, int delayMs})>[];
    for (final name in ordered) {
      if (!ref.read(isStartProvider)) return null;
      final endpoint = endpointMap[name] ?? '';
      if (endpoint.isNotEmpty &&
          _isEndpointCooledDown(endpoint) &&
          alive.isNotEmpty) {
        continue;
      }

      var delayMs = -1;
      try {
        final res = await coreApi.testDelay(
          name,
          url: delayTestUrl,
          timeout: delayTimeout.inMilliseconds,
        );
        delayMs = res.value;
      } catch (_) {
        delayMs = -1;
      }

      if (delayMs <= 0) {
        commonPrint.log(
          '[WarpOptimizer] $name ($endpoint): delay timeout (skipped without switching)',
          logLevel: LogLevel.info,
        );
        if (endpoint.isNotEmpty) {
          _markEndpointCooldown(endpoint);
        }
        continue;
      }

      alive.add((name: name, endpoint: endpoint, delayMs: delayMs));
      if (name == currentNow && delayMs <= apacMaxRttMs) {
        break;
      }
    }

    if (alive.isEmpty) {
      return null;
    }

    alive.sort((a, b) => a.delayMs.compareTo(b.delayMs));

    // Fast path: if the best alive endpoint was recently verified >= 2.0 MB/s and
    // still has low RTT, keep/select it immediately without saturating the link.
    final top = alive.first;
    final now = DateTime.now();
    if (!forceSpeedTest &&
        top.endpoint.isNotEmpty &&
        top.endpoint == _lastVerifiedEndpoint &&
        _lastVerifiedSpeedMBps >= minSpeedMBps &&
        _lastVerifiedAt != null &&
        now.difference(_lastVerifiedAt!) < _verifiedCacheTtl &&
        top.delayMs <= apacMaxRttMs) {
      if (currentNow != top.name) {
        await proxiesAction.changeProxy(
          groupName: groupName,
          proxyName: top.name,
        );
      }
      return _WarpProbeResult(
        name: top.name,
        endpoint: top.endpoint,
        delayMs: top.delayMs,
        speedMBps: _lastVerifiedSpeedMBps,
        colo: _lastVerifiedColo,
      );
    }

    // Phase 2: Switch to the lowest-latency alive node first so live traffic is immediately fast,
    // then run a brief steady-state speed check to verify >= 2.0 MB/s.
    _WarpProbeResult? best;
    for (final item in alive) {
      if (!ref.read(isStartProvider)) return null;
      await proxiesAction.changeProxy(
        groupName: groupName,
        proxyName: item.name,
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));

      final trace = await _probeCloudflareTrace(mixedPort);
      final effectiveDelay = item.delayMs > 0 ? item.delayMs : trace.rttMs;
      final speedMBps = await _measureSteadySpeedMBps(mixedPort);
      final candidate = _WarpProbeResult(
        name: item.name,
        endpoint: item.endpoint,
        delayMs: effectiveDelay,
        speedMBps: speedMBps,
        colo: trace.colo,
      );
      commonPrint.log(
        '[WarpOptimizer] ${candidate.name} (${candidate.endpoint} · ${candidate.colo.isEmpty ? '?' : candidate.colo}): ${candidate.delayMs}ms, ${candidate.speedMBps.toStringAsFixed(2)} MB/s',
        logLevel: LogLevel.info,
      );

      if (candidate.speedMBps < minSpeedMBps) {
        if (item.endpoint.isNotEmpty) {
          _markEndpointCooldown(item.endpoint);
        }
        continue;
      }

      if (best == null || _isBetterCandidate(candidate, best)) {
        best = candidate;
      }

      if (_isFastLowLatencyPick(candidate)) {
        break;
      }
    }

    if (best != null) {
      await proxiesAction.changeProxy(
        groupName: groupName,
        proxyName: best.name,
      );
    }
    return best;
  }

  bool _isApacColo(String colo) =>
      _apacColos.contains(colo.trim().toUpperCase());

  bool _isFastLowLatencyPick(_WarpProbeResult p) {
    if (p.speedMBps < goodEnoughMBps) return false;
    if (p.delayMs <= 0) return true;
    if (p.delayMs <= lowLatencyRttMs) return true;
    return _isApacColo(p.colo) && p.delayMs <= apacMaxRttMs;
  }

  // Ported from Lumina Android (xehn-android/engine/warp/endpoint_speed.go:isBetterEndpointPick).
  bool _isBetterCandidate(_WarpProbeResult cand, _WarpProbeResult cur) {
    if (cur.speedMBps <= 0) return cand.speedMBps > 0;
    if (cand.speedMBps >= minSpeedMBps &&
        cur.speedMBps >= minSpeedMBps &&
        cand.delayMs > 0 &&
        cur.delayMs > 0) {
      final candNear =
          cand.delayMs <= lowLatencyRttMs ||
          (_isApacColo(cand.colo) && cand.delayMs <= apacMaxRttMs);
      final curNear =
          cur.delayMs <= lowLatencyRttMs ||
          (_isApacColo(cur.colo) && cur.delayMs <= apacMaxRttMs);
      if (candNear != curNear) {
        if (candNear) {
          return cand.speedMBps >= plentySpeedMBps ||
              cur.speedMBps < cand.speedMBps * 3.0;
        }
        return !(cur.speedMBps >= plentySpeedMBps ||
            cand.speedMBps < cur.speedMBps * 3.0);
      }
      if (cand.delayMs + 25 < cur.delayMs &&
          (cand.speedMBps >= plentySpeedMBps ||
              cur.speedMBps < cand.speedMBps * 2.0)) {
        return true;
      }
      if (cur.delayMs + 25 < cand.delayMs &&
          (cur.speedMBps >= plentySpeedMBps ||
              cand.speedMBps < cur.speedMBps * 2.0)) {
        return false;
      }
    }
    return cand.speedMBps > cur.speedMBps;
  }

  void _markEndpointCooldown(String endpoint) {
    final trimmed = endpoint.trim();
    if (trimmed.isEmpty) return;
    final until = DateTime.now().add(_endpointCooldownTtl);
    _endpointCooldown[trimmed] = until;
    final colon = trimmed.lastIndexOf(':');
    if (colon > 0) {
      _endpointCooldown[trimmed.substring(0, colon)] = until;
    }
  }

  bool _isEndpointCooledDown(String endpoint) {
    final trimmed = endpoint.trim();
    if (trimmed.isEmpty) return false;
    final now = DateTime.now();
    final untilEp = _endpointCooldown[trimmed];
    if (untilEp != null && now.isBefore(untilEp)) return true;
    final colon = trimmed.lastIndexOf(':');
    if (colon > 0) {
      final untilIp = _endpointCooldown[trimmed.substring(0, colon)];
      if (untilIp != null && now.isBefore(untilIp)) return true;
    }
    return false;
  }

  List<({String ip, int port})> _sampleEndpoints(
    int count, {
    required bool useSeedFirst,
  }) {
    final picked = <({String ip, int port})>[];
    final usedSubnets = <String>{};

    if (useSeedFirst) {
      for (final seed in _seedEndpoints) {
        if (picked.length >= count) break;
        final epStr = '${seed.ip}:${seed.port}';
        if (!_isEndpointCooledDown(epStr)) {
          picked.add(seed);
          usedSubnets.add(_subnetOf(seed.ip));
        }
      }
    }

    var guard = 0;
    while (picked.length < count && guard < 60) {
      guard++;
      final usePriority = picked.length < 2 || _rng.nextInt(4) != 0;
      final poolList = usePriority ? _priorityPoolsV4 : _secondaryPoolsV4;
      final prefix = poolList[_rng.nextInt(poolList.length)];
      if (usedSubnets.contains(prefix) && guard < 30) continue;
      final host = 1 + _rng.nextInt(254);
      final ip = '$prefix.$host';
      final port = _probePorts[_rng.nextInt(_probePorts.length)];
      if (_isEndpointCooledDown('$ip:$port') && guard < 40) continue;
      picked.add((ip: ip, port: port));
      usedSubnets.add(prefix);
    }
    return picked;
  }

  String _subnetOf(String ip) {
    final parts = ip.split('.');
    if (parts.length == 4) {
      return '${parts[0]}.${parts[1]}.${parts[2]}';
    }
    return ip;
  }

  Future<Map<String, String>> _readWarpEndpointsFromProfile(
    WidgetRef ref,
  ) async {
    final result = <String, String>{};
    try {
      final profileId = ref.read(currentProfileIdProvider);
      if (profileId == null) return result;
      final profilePath = await appPath.getProfilePath(profileId.toString());
      final file = File(profilePath);
      if (!file.existsSync()) return result;

      final lines = (await file.readAsString()).split('\n');
      final warpHeaderRe = RegExp(
        r'''^\s*-\s+name:\s*["']?(WARP[^"'\r\n]*)["']?\s*$''',
        caseSensitive: false,
      );
      final nextItemRe = RegExp(r'^\s*-\s+name:');
      final topKeyRe = RegExp(r'^[a-zA-Z0-9_-]+:');

      var inProxies = false;
      String? currentName;
      String? currentServer;
      String? currentPort;

      void flush() {
        final name = currentName;
        final server = currentServer;
        final port = currentPort;
        if (name != null && server != null && port != null) {
          result[name] = '$server:$port';
        }
        currentName = null;
        currentServer = null;
        currentPort = null;
      }

      for (final rawLine in lines) {
        final line = rawLine.endsWith('\r')
            ? rawLine.substring(0, rawLine.length - 1)
            : rawLine;
        final trimmed = line.trim();
        if (trimmed == 'proxies:') {
          flush();
          inProxies = true;
          continue;
        }
        if (inProxies && topKeyRe.hasMatch(line)) {
          flush();
          inProxies = false;
          continue;
        }
        if (!inProxies) continue;

        final header = warpHeaderRe.firstMatch(line);
        if (header != null) {
          flush();
          currentName = header.group(1)?.trim();
          continue;
        }
        if (currentName != null && nextItemRe.hasMatch(line)) {
          flush();
          continue;
        }
        if (currentName != null) {
          if (trimmed.startsWith('server:')) {
            currentServer = trimmed
                .substring('server:'.length)
                .trim()
                .replaceAll('"', '')
                .replaceAll("'", '');
          } else if (trimmed.startsWith('port:')) {
            currentPort = trimmed.substring('port:'.length).trim();
          }
        }
      }
      flush();
    } catch (_) {
      // Non-fatal: endpoint display degrades gracefully to proxy name.
    }
    return result;
  }

  Future<bool> _rotateWarpEndpointsInProfile(
    WidgetRef ref,
    int warpCount, {
    required bool useSeedFirst,
    required _AwgPreset preset,
  }) async {
    final profile = ref.read(currentProfileProvider);
    final profileId = profile?.id ?? ref.read(currentProfileIdProvider);
    if (profileId == null) return false;
    final profilePath = await appPath.getProfilePath(profileId.toString());
    final file = File(profilePath);
    if (!file.existsSync()) return false;

    final raw = await file.readAsString();
    final endpoints = _sampleEndpoints(warpCount, useSeedFirst: useSeedFirst);
    final updated = _hardenProfileYaml(
      raw,
      rotateEndpoints: endpoints,
      preset: preset,
      patchRulesAndDns: profile?.scriptId == null,
    );
    if (updated == null || updated == raw) return false;

    await file.writeAsString(updated);
    commonPrint.log(
      '[WarpOptimizer] rotated WARP endpoints (${preset.name}) -> ${endpoints.map((e) => '${e.ip}:${e.port}').join(', ')}',
      logLevel: LogLevel.info,
    );
    return ref
        .read(setupActionProvider.notifier)
        .applyProfile(silence: true, force: true);
  }

  String? _hardenProfileYaml(
    String yaml, {
    List<({String ip, int port})>? rotateEndpoints,
    required _AwgPreset preset,
    bool patchRulesAndDns = true,
  }) {
    final hadWarp = yaml.toUpperCase().contains('WARP');
    if (!hadWarp) return null;

    var patched = _patchWarpBlocksInYaml(
      yaml,
      rotateEndpoints: rotateEndpoints,
      preset: preset,
    );
    if (patchRulesAndDns) {
      patched = _patchRulesInYaml(patched);
      patched = _patchDnsInYaml(patched);
    }
    return patched;
  }

  String _patchWarpBlocksInYaml(
    String yaml, {
    List<({String ip, int port})>? rotateEndpoints,
    required _AwgPreset preset,
  }) {
    final lines = yaml.split('\n');
    final out = <String>[];

    final warpHeaderRe = RegExp(
      r'''^(\s*)-\s+name:\s*["']?WARP''',
      caseSensitive: false,
    );
    final nextItemRe = RegExp(r'^(\s*)-\s+name:');
    final topKeyRe = RegExp(r'^[a-zA-Z0-9_-]+:');

    var epIdx = 0;
    var inProxies = false;
    var inWarpBlock = false;
    var inAwgBlock = false;
    var inIpStackBlock = false;
    var blockIndent = '    ';

    var sawMtu = false;
    var sawUdp = false;
    var sawKeepalive = false;
    var sawRemoteDns = false;
    var sawDns = false;
    var sawIpStack = false;
    var sawIpStackCc = false;
    var sawAwg = false;
    var sawJc = false;
    var sawJmin = false;
    var sawJmax = false;
    var sawS1 = false;
    var sawS2 = false;
    var sawH1 = false;
    var sawH2 = false;
    var sawH3 = false;
    var sawH4 = false;
    var sawI1 = false;

    // On first-time hardening (no ip-stack in YAML yet), seed WARP-1 onto Shanghai APAC 8.35.211.202:2408
    // if it is still sitting on the legacy 162.159.195.1 / 162.159.192.x subscription default.
    final needsInitialSeed =
        rotateEndpoints == null && !yaml.contains('congestion-controller:');

    void insertBeforeTrailingBlanks(List<String> additions) {
      if (additions.isEmpty) return;
      var insertAt = out.length;
      while (insertAt > 0 && out[insertAt - 1].trim().isEmpty) {
        insertAt--;
      }
      out.insertAll(insertAt, additions);
    }

    void closeAwgBlock(List<String> target) {
      if (!inAwgBlock) return;
      if (!sawJc) target.add('$blockIndent  jc: ${preset.jc}');
      if (!sawJmin) target.add('$blockIndent  jmin: ${preset.jmin}');
      if (!sawJmax) target.add('$blockIndent  jmax: ${preset.jmax}');
      if (!sawS1) target.add('$blockIndent  s1: 0');
      if (!sawS2) target.add('$blockIndent  s2: 0');
      if (!sawH1) target.add('$blockIndent  h1: 1');
      if (!sawH2) target.add('$blockIndent  h2: 2');
      if (!sawH3) target.add('$blockIndent  h3: 3');
      if (!sawH4) target.add('$blockIndent  h4: 4');
      if (!sawI1 && preset.i1.isNotEmpty) {
        target.add('$blockIndent  i1: "${preset.i1}"');
      }
      inAwgBlock = false;
    }

    void closeIpStackBlock(List<String> target) {
      if (!inIpStackBlock) return;
      if (!sawIpStackCc) {
        target.add('$blockIndent  congestion-controller: $targetCongestion');
      }
      inIpStackBlock = false;
    }

    void flushWarpBlock() {
      if (!inWarpBlock) return;
      final additions = <String>[];
      closeAwgBlock(additions);
      closeIpStackBlock(additions);
      if (!sawMtu) additions.add('${blockIndent}mtu: $targetTunMtu');
      if (!sawUdp) additions.add('${blockIndent}udp: true');
      if (!sawKeepalive) {
        additions.add('${blockIndent}persistent-keepalive: 15');
      }
      if (!sawRemoteDns) {
        additions.add('${blockIndent}remote-dns-resolve: true');
      }
      if (!sawDns) {
        additions.add('${blockIndent}dns: [1.1.1.1, 8.8.8.8, 1.0.0.1]');
      }
      if (!sawIpStack) {
        additions.add('${blockIndent}ip-stack:');
        additions.add('$blockIndent  congestion-controller: $targetCongestion');
      }
      if (!sawAwg) {
        additions.add('${blockIndent}amnezia-wg-option:');
        additions.add('$blockIndent  jc: ${preset.jc}');
        additions.add('$blockIndent  jmin: ${preset.jmin}');
        additions.add('$blockIndent  jmax: ${preset.jmax}');
        additions.add('$blockIndent  s1: 0');
        additions.add('$blockIndent  s2: 0');
        additions.add('$blockIndent  h1: 1');
        additions.add('$blockIndent  h2: 2');
        additions.add('$blockIndent  h3: 3');
        additions.add('$blockIndent  h4: 4');
        if (preset.i1.isNotEmpty) {
          additions.add('$blockIndent  i1: "${preset.i1}"');
        }
      }
      insertBeforeTrailingBlanks(additions);

      inWarpBlock = false;
      inAwgBlock = false;
      inIpStackBlock = false;
      sawMtu = false;
      sawUdp = false;
      sawKeepalive = false;
      sawRemoteDns = false;
      sawDns = false;
      sawIpStack = false;
      sawIpStackCc = false;
      sawAwg = false;
      sawJc = false;
      sawJmin = false;
      sawJmax = false;
      sawS1 = false;
      sawS2 = false;
      sawH1 = false;
      sawH2 = false;
      sawH3 = false;
      sawH4 = false;
      sawI1 = false;
      epIdx++;
    }

    for (final rawLine in lines) {
      final line = rawLine.endsWith('\r')
          ? rawLine.substring(0, rawLine.length - 1)
          : rawLine;
      final trimmed = line.trim();

      if (trimmed == 'proxies:') {
        flushWarpBlock();
        inProxies = true;
        out.add(line);
        continue;
      }

      if (inProxies && topKeyRe.hasMatch(line)) {
        flushWarpBlock();
        inProxies = false;
      }

      if (inProxies && warpHeaderRe.hasMatch(line)) {
        flushWarpBlock();
        inWarpBlock = true;
        final leading = warpHeaderRe.firstMatch(line)?.group(1) ?? '  ';
        blockIndent = '$leading  ';
        out.add(line);
        continue;
      }

      if (inWarpBlock &&
          (nextItemRe.hasMatch(line) || topKeyRe.hasMatch(line))) {
        flushWarpBlock();
      }

      if (inWarpBlock) {
        final lineIndent = line.substring(
          0,
          line.length - line.trimLeft().length,
        );

        if (inAwgBlock &&
            trimmed.isNotEmpty &&
            lineIndent.length <= blockIndent.length) {
          closeAwgBlock(out);
        }
        if (inIpStackBlock &&
            trimmed.isNotEmpty &&
            lineIndent.length <= blockIndent.length) {
          closeIpStackBlock(out);
        }

        if (inAwgBlock) {
          if (trimmed.startsWith('jc:')) {
            sawJc = true;
            out.add('$blockIndent  jc: ${preset.jc}');
            continue;
          }
          if (trimmed.startsWith('jmin:')) {
            sawJmin = true;
            out.add('$blockIndent  jmin: ${preset.jmin}');
            continue;
          }
          if (trimmed.startsWith('jmax:')) {
            sawJmax = true;
            out.add('$blockIndent  jmax: ${preset.jmax}');
            continue;
          }
          if (trimmed.startsWith('s1:')) {
            sawS1 = true;
            out.add(line);
            continue;
          }
          if (trimmed.startsWith('s2:')) {
            sawS2 = true;
            out.add(line);
            continue;
          }
          if (trimmed.startsWith('h1:')) {
            sawH1 = true;
            out.add(line);
            continue;
          }
          if (trimmed.startsWith('h2:')) {
            sawH2 = true;
            out.add(line);
            continue;
          }
          if (trimmed.startsWith('h3:')) {
            sawH3 = true;
            out.add(line);
            continue;
          }
          if (trimmed.startsWith('h4:')) {
            sawH4 = true;
            out.add(line);
            continue;
          }
          if (trimmed.startsWith('i1:')) {
            sawI1 = true;
            if (preset.i1.isNotEmpty) {
              out.add('$blockIndent  i1: "${preset.i1}"');
            }
            continue;
          }
          out.add(line);
          continue;
        }

        if (inIpStackBlock) {
          if (trimmed.startsWith('congestion-controller:')) {
            sawIpStackCc = true;
            out.add('$blockIndent  congestion-controller: $targetCongestion');
            continue;
          }
          out.add(line);
          continue;
        }

        final rotateEp =
            rotateEndpoints != null && epIdx < rotateEndpoints.length
            ? rotateEndpoints[epIdx]
            : (needsInitialSeed && epIdx == 0 ? _seedEndpoints.first : null);

        if (trimmed.startsWith('server:') && rotateEp != null) {
          out.add('${lineIndent}server: ${rotateEp.ip}');
          continue;
        }
        if (trimmed.startsWith('port:') && rotateEp != null) {
          out.add('${lineIndent}port: ${rotateEp.port}');
          continue;
        }
        if (trimmed.startsWith('mtu:')) {
          sawMtu = true;
          out.add('${lineIndent}mtu: $targetTunMtu');
          continue;
        }
        if (trimmed.startsWith('udp:')) {
          sawUdp = true;
          out.add('${lineIndent}udp: true');
          continue;
        }
        if (trimmed.startsWith('persistent-keepalive:')) {
          sawKeepalive = true;
          out.add('${lineIndent}persistent-keepalive: 15');
          continue;
        }
        if (trimmed.startsWith('remote-dns-resolve:')) {
          sawRemoteDns = true;
          out.add('${lineIndent}remote-dns-resolve: true');
          continue;
        }
        if (trimmed.startsWith('dns:')) {
          sawDns = true;
          final afterColon = trimmed.substring('dns:'.length).trim();
          if (afterColon.startsWith('[') && afterColon.endsWith(']')) {
            out.add('${lineIndent}dns: [1.1.1.1, 8.8.8.8, 1.0.0.1]');
            continue;
          }
          out.add(line);
          continue;
        }
        if (trimmed.startsWith('ip-stack:')) {
          sawIpStack = true;
          inIpStackBlock = true;
          out.add(line);
          continue;
        }
        if (trimmed.startsWith('amnezia-wg-option:')) {
          sawAwg = true;
          inAwgBlock = true;
          out.add(line);
          continue;
        }
      }

      out.add(line);
    }

    flushWarpBlock();
    return out.join('\n');
  }

  String _patchRulesInYaml(String yaml) {
    final lines = yaml.split('\n');
    final out = <String>[];
    final topKeyRe = RegExp(r'^[a-zA-Z0-9_-]+:');

    var inRules = false;
    String? ytGroup;
    final existingRules = <String>{};

    // First pass: detect YouTube group name and collect existing rules.
    for (final rawLine in lines) {
      final line = rawLine.endsWith('\r')
          ? rawLine.substring(0, rawLine.length - 1)
          : rawLine;
      final trimmed = line.trim();
      if (trimmed == 'rules:') {
        inRules = true;
        continue;
      }
      if (inRules && topKeyRe.hasMatch(line)) {
        inRules = false;
        continue;
      }
      if (inRules && trimmed.startsWith('- ')) {
        final ruleBody = trimmed
            .substring(2)
            .trim()
            .replaceAll('"', '')
            .replaceAll("'", '');
        existingRules.add(ruleBody.toLowerCase());
        if (ytGroup == null) {
          final m = RegExp(
            r'^DOMAIN-SUFFIX,(?:youtube\.com|googlevideo\.com),([^,]+)',
            caseSensitive: false,
          ).firstMatch(ruleBody);
          if (m != null) {
            ytGroup = m.group(1)?.trim();
          }
        }
      }
    }

    final missingYtRules = <String>[];
    if (ytGroup != null && ytGroup.isNotEmpty) {
      final desired = [
        'GEOSITE,youtube,$ytGroup',
        'DOMAIN-SUFFIX,youtubei.googleapis.com,$ytGroup',
        'DOMAIN-SUFFIX,jnn-pa.googleapis.com,$ytGroup',
        'DOMAIN-SUFFIX,youtube-nocookie.com,$ytGroup',
        'DOMAIN-SUFFIX,yt3.ggpht.com,$ytGroup',
      ];
      for (final r in desired) {
        if (!existingRules.contains(r.toLowerCase())) {
          missingYtRules.add(r);
        }
      }
    }

    // Second pass: upgrade QUIC REJECT -> REJECT-DROP and insert missing YouTube rules.
    inRules = false;
    var insertedYt = false;
    for (final rawLine in lines) {
      final line = rawLine.endsWith('\r')
          ? rawLine.substring(0, rawLine.length - 1)
          : rawLine;
      final trimmed = line.trim();
      if (trimmed == 'rules:') {
        inRules = true;
        out.add(line);
        continue;
      }
      if (inRules && topKeyRe.hasMatch(line)) {
        inRules = false;
      }
      if (inRules && trimmed.startsWith('- ')) {
        // 1) Upgrade UDP/443 QUIC block rule from REJECT to REJECT-DROP.
        if (trimmed.contains('UDP') &&
            trimmed.contains('DST-PORT,443') &&
            trimmed.endsWith(',REJECT')) {
          out.add(
            '${line.substring(0, line.length - ',REJECT'.length)},REJECT-DROP',
          );
          continue;
        }
        // 2) Insert missing YouTube rules right before youtube.com / googlevideo.com.
        if (!insertedYt &&
            missingYtRules.isNotEmpty &&
            (trimmed.contains('youtube.com,') ||
                trimmed.contains('googlevideo.com,'))) {
          final indent = line.substring(0, line.indexOf('-'));
          for (final r in missingYtRules) {
            out.add('$indent- $r');
          }
          insertedYt = true;
        }
      }
      out.add(line);
    }
    return out.join('\n');
  }

  String _patchDnsInYaml(String yaml) {
    final lines = yaml.split('\n');
    final topKeyRe = RegExp(r'^[a-zA-Z0-9_-]+:');

    var inDns = false;
    var hasDnsSection = false;
    var hasNameserverPolicy = false;
    var dnsEndIndex = -1;

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].endsWith('\r')
          ? lines[i].substring(0, lines[i].length - 1)
          : lines[i];
      final trimmed = line.trim();
      if (trimmed == 'dns:') {
        inDns = true;
        hasDnsSection = true;
        continue;
      }
      if (inDns) {
        if (trimmed.startsWith('nameserver-policy:')) {
          hasNameserverPolicy = true;
        }
        if (topKeyRe.hasMatch(line)) {
          dnsEndIndex = i;
          inDns = false;
          break;
        }
      }
    }

    if (!hasDnsSection || hasNameserverPolicy) {
      return yaml;
    }

    final out = <String>[
      for (final rawLine in lines)
        rawLine.endsWith('\r')
            ? rawLine.substring(0, rawLine.length - 1)
            : rawLine,
    ];
    var insertAt = dnsEndIndex == -1 ? out.length : dnsEndIndex;
    while (insertAt > 0 && out[insertAt - 1].trim().isEmpty) {
      insertAt--;
    }
    out.insertAll(insertAt, const [
      '  nameserver-policy:',
      "    'geosite:cn': ['223.5.5.5', '119.29.29.29']",
      "    'geosite:geolocation-!cn': ['https://1.1.1.1/dns-query', 'https://8.8.8.8/dns-query']",
    ]);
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
    _notify('$reason，已自动回退至 $fallbackProxy', level: BannerLevel.warning);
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

  Future<bool> _isLocalProxyReady(int port) async {
    if (port <= 0) return false;
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(milliseconds: 800),
      );
      socket.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<({String colo, int rttMs, bool warpOn})> _probeCloudflareTrace(
    int mixedPort,
  ) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    client.findProxy = (_) => 'PROXY 127.0.0.1:$mixedPort';
    try {
      final uri = Uri.https('speed.cloudflare.com', '/cdn-cgi/trace');
      final sw = Stopwatch()..start();
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 3));
      req.headers.set(
        HttpHeaders.userAgentHeader,
        'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36',
      );
      final resp = await req.close().timeout(const Duration(seconds: 3));
      if (resp.statusCode != 200) {
        return (colo: '', rttMs: -1, warpOn: false);
      }
      final body = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 2));
      sw.stop();
      var colo = '';
      var warpOn = false;
      for (final line in body.split('\n')) {
        if (line.startsWith('colo=')) {
          colo = line.substring(5).trim().toUpperCase();
        } else if (line.startsWith('warp=')) {
          warpOn = line.substring(5).trim() != 'off';
        }
      }
      return (colo: colo, rttMs: sw.elapsedMilliseconds, warpOn: warpOn);
    } catch (_) {
      return (colo: '', rttMs: -1, warpOn: false);
    } finally {
      client.close(force: true);
    }
  }

  // Ported from Lumina Android (xehn-android/engine/warp/speedprobe.go):
  // 4 concurrent streams + Referer/Origin headers + 800ms warmup + 250ms tick median over 2s window.
  Future<double> _measureSteadySpeedMBps(int mixedPort) async {
    final clients = <HttpClient>[];
    var totalBytes = 0;
    var doneStreams = 0;
    var stopped = false;

    void closeAll() {
      if (stopped) return;
      stopped = true;
      for (final c in clients) {
        try {
          c.close(force: true);
        } catch (_) {}
      }
    }

    final uri = Uri(
      scheme: 'https',
      host: 'speed.cloudflare.com',
      path: '/__down',
      queryParameters: {'bytes': '$_streamRequestBytes'},
    );

    final workers = List<Future<void>>.generate(_speedStreams, (_) async {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 4);
      client.findProxy = (_) => 'PROXY 127.0.0.1:$mixedPort';
      clients.add(client);
      try {
        final req = await client
            .getUrl(uri)
            .timeout(const Duration(seconds: 4));
        req.headers.set('Referer', 'https://speed.cloudflare.com/');
        req.headers.set('Origin', 'https://speed.cloudflare.com');
        req.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
        req.headers.set(
          HttpHeaders.userAgentHeader,
          'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36',
        );
        final resp = await req.close().timeout(const Duration(seconds: 4));
        if (resp.statusCode != 200) return;
        await for (final chunk in resp) {
          if (stopped) break;
          totalBytes += chunk.length;
        }
      } catch (_) {
        // Expected on force-close when sampling window finishes.
      } finally {
        doneStreams++;
      }
    });

    try {
      // Wait for first byte (up to 4.5s).
      final readyDeadline = DateTime.now().add(
        const Duration(milliseconds: 4500),
      );
      while (totalBytes == 0 &&
          doneStreams < _speedStreams &&
          DateTime.now().isBefore(readyDeadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      if (totalBytes == 0) {
        return 0.0;
      }

      // Warmup to discard TCP slow-start.
      await Future<void>.delayed(_warmupDuration);

      // Sample 250ms ticks over 2s window, drop first 2 buffer-drain ticks, take median.
      final ratesMBps = <double>[];
      var prevBytes = totalBytes;
      var prevAt = DateTime.now();
      final sampleDeadline = prevAt.add(_sampleWindow);

      while (DateTime.now().isBefore(sampleDeadline)) {
        await Future<void>.delayed(_sampleTick);
        final now = DateTime.now();
        final curBytes = totalBytes;
        final dtSec = now.difference(prevAt).inMicroseconds / 1000000.0;
        if (dtSec >= 0.15) {
          final deltaMB = (curBytes - prevBytes) / (1024 * 1024);
          ratesMBps.add(deltaMB / dtSec);
        }
        prevBytes = curBytes;
        prevAt = now;
      }

      if (ratesMBps.isEmpty) return 0.0;
      final steady = ratesMBps.length > 3 ? ratesMBps.sublist(2) : ratesMBps;
      steady.sort();
      final mid = steady.length ~/ 2;
      if (steady.length.isOdd) {
        return steady[mid];
      }
      return (steady[mid - 1] + steady[mid]) / 2.0;
    } finally {
      closeAll();
      unawaited(Future.wait<void>(workers).then((_) {}, onError: (_) {}));
    }
  }

  void dispose() {
    _debounceTimer?.cancel();
    _periodicTimer?.cancel();
  }
}
