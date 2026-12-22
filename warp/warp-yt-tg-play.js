// FlClash 扩展脚本：极简 2 组
//   - 🚀 海外默认 (VPS)：Facebook / Muse / AI / 推特 / Google 账号等对 IP 要求高、防封号的站点
//   - 🎬 YouTube/TG/Play (WARP)：YouTube + Telegram + Google Play 商店下载等不挑 IP 的大流量站点（省 VPS 流量）
// 直接绑定在远程订阅上使用：
//   - 完整保留订阅流量统计（Subscription-Userinfo）与远程自动更新
//   - 随时可在 FlClash「配置 -> 配置资源 -> 脚本」里直接增删域名，无需重新编译 App
// =========================================================================

// 【1】额外想走 WARP 的低风控大流量域名（可随时增删）
const EXTRA_WARP_DOMAINS = [
  'speed.cloudflare.com',
  // 如需 GitHub 大文件下载也省 VPS 流量，可取消下面两行注释：
  // 'objects.githubusercontent.com',
  // 'release-assets.githubusercontent.com',
];

// 【2】额外强制直连的域名（按需自行填写，如公司内网域名等）
const EXTRA_DIRECT_DOMAINS = [
  // 'example.com',
];

// Google Play 商店 & 下载 CDN -> 走 WARP（放在 GEOSITE,cn 之前，避免走国内导致 CDN 错配卡死）
const GOOGLE_PLAY_WARP_DOMAINS = [
  'play.google.com',
  'play.googleapis.com',
  'play-fe.googleapis.com',
  'play-lh.googleusercontent.com',
  'android.clients.google.com',
  'android.googleapis.com',
  'services.googleapis.cn',
  'googleapis.cn',
  'dl.google.com',
  'dl-ssl.google.com',
  'gvt1.com',
  'gvt2.com',
  'gvt3.com',
  'xn--ngstr-lra8j.com',
];

// YouTube -> 走 WARP
const YOUTUBE_WARP_DOMAINS = [
  'youtube.com',
  'googlevideo.com',
  'ytimg.com',
  'ggpht.com',
  'youtu.be',
  'youtubei.googleapis.com',
  'jnn-pa.googleapis.com',
  'youtube-nocookie.com',
  'yt3.ggpht.com',
];

// Telegram -> 走 WARP（含官方 DC IP 段）
const TELEGRAM_WARP_DOMAINS = [
  't.me',
  'tdesktop.com',
  'telegra.ph',
  'telegram.me',
  'telegram.org',
  'telesco.pe',
  'tx.me',
];

const TELEGRAM_WARP_CIDRS = [
  '91.105.192.0/23',
  '91.108.4.0/22',
  '91.108.8.0/22',
  '91.108.12.0/22',
  '91.108.16.0/22',
  '91.108.20.0/22',
  '91.108.56.0/22',
  '95.161.64.0/20',
  '149.154.160.0/20',
  '185.76.151.0/24',
];

const VPS_GROUP = '🚀 海外默认 (VPS)';
const WARP_GROUP = '🎬 YouTube/TG/Play (WARP)';

const main = (config) => {
  const proxies = Array.isArray(config.proxies) ? config.proxies : [];
  const warpNames = [];
  const vpsNames = [];

  // 亚太直连种子端点（仅当订阅里仍是失效默认 IP 时自动替换，不会覆盖 WarpSpeedOptimizer 后续优选写入的新 IP）
  const SEED_ENDPOINTS = [
    { server: '8.35.211.202', port: 2408 },
    { server: '8.39.125.176', port: 2408 },
    { server: '8.35.211.100', port: 2408 },
  ];
  let warpSeedIdx = 0;

  for (const p of proxies) {
    if (!p || !p.name) continue;
    if (String(p.name).toUpperCase().startsWith('WARP')) {
      warpNames.push(p.name);
      const srv = String(p.server || '').trim();
      const isLegacyDead =
        !srv ||
        srv.includes('cloudflareclient.com') ||
        srv.startsWith('162.159.192.') ||
        srv.startsWith('162.159.195.') ||
        srv.startsWith('162.159.193.');
      if (isLegacyDead && warpSeedIdx < SEED_ENDPOINTS.length) {
        p.server = SEED_ENDPOINTS[warpSeedIdx].server;
        p.port = SEED_ENDPOINTS[warpSeedIdx].port;
      }
      warpSeedIdx++;

      p.mtu = 1280;
      p.udp = true;
      p['persistent-keepalive'] = 15;
      p['remote-dns-resolve'] = true;
      p.dns = ['1.1.1.1', '8.8.8.8', '1.0.0.1'];
      p['ip-stack'] = { 'congestion-controller': 'bbr' };
      const awg = Object.assign({}, p['amnezia-wg-option'] || {});
      if (!awg.i1) {
        awg.jc = 3;
        awg.jmin = 8;
        awg.jmax = 32;
        awg.s1 = 0;
        awg.s2 = 0;
        awg.h1 = 1;
        awg.h2 = 2;
        awg.h3 = 3;
        awg.h4 = 4;
        awg.i1 = '<r 2><b 0x858000010001000000000669636c6f756403636f6d0000010001c00c000100010000105a00044d583737>';
      }
      p['amnezia-wg-option'] = awg;
    } else {
      vpsNames.push(p.name);
    }
  }

  const pickOrder = (list, preferred) => {
    const set = new Set(list);
    const out = [];
    for (const name of preferred) {
      if (set.has(name)) {
        out.push(name);
        set.delete(name);
      }
    }
    for (const rest of set) out.push(rest);
    return out;
  };

  // 日常海外默认（保留全部 VPS 节点含 VPNGate）
  const defaultVpsOrder = pickOrder(vpsNames, [
    'NoSLA-HY2-443',
    '🇺🇸 GCP-Reality',
    '🇺🇸 GCP-Hy2',
    'NoSLA-REALITY-443',
    'NoSLA-VPNGate-443',
  ]);

  // WARP 兜底顺序（测速不足 2 MB/s 时自动切回 NoSLA，同时保留全部 VPS 节点含 VPNGate）
  const warpFallbackVps = pickOrder(vpsNames, [
    'NoSLA-HY2-443',
    'NoSLA-REALITY-443',
    '🇺🇸 GCP-Hy2',
    '🇺🇸 GCP-Reality',
    'NoSLA-VPNGate-443',
  ]);

  config['proxy-groups'] = [
    {
      name: VPS_GROUP,
      type: 'select',
      proxies: [...defaultVpsOrder, WARP_GROUP, 'DIRECT'],
    },
    {
      name: WARP_GROUP,
      type: 'select',
      proxies: [...warpNames, ...warpFallbackVps, 'DIRECT'],
    },
  ];

  config.tun = Object.assign({}, config.tun || {}, {
    mtu: 1280,
    'congestion-controller': 'bbr',
  });

  config.dns = Object.assign({}, config.dns || {}, {
    enable: true,
    ipv6: false,
    'enhanced-mode': 'fake-ip',
    'nameserver-policy': {
      'geosite:cn': ['223.5.5.5', '119.29.29.29'],
      'geosite:geolocation-!cn': [
        'https://1.1.1.1/dns-query',
        'https://8.8.8.8/dns-query',
      ],
    },
  });

  const serverDirectRules = [
    'IP-CIDR,162.159.192.0/22,DIRECT,no-resolve',
    'IP-CIDR,8.35.211.0/24,DIRECT,no-resolve',
    'IP-CIDR,8.39.125.0/24,DIRECT,no-resolve',
  ];
  const seenIps = new Set();
  for (const p of proxies) {
    const s = p && p.server ? String(p.server).trim() : '';
    if (/^\d+\.\d+\.\d+\.\d+$/.test(s) && !seenIps.has(s)) {
      seenIps.add(s);
      serverDirectRules.push(`IP-CIDR,${s}/32,DIRECT,no-resolve`);
    }
  }

  config.rules = [
    ...serverDirectRules,
    ...EXTRA_DIRECT_DOMAINS.map((d) => `DOMAIN-SUFFIX,${d},DIRECT`),
    'IP-CIDR,172.16.0.0/12,DIRECT,no-resolve',
    'IP-CIDR,2.0.0.0/24,DIRECT,no-resolve',
    'GEOSITE,private,DIRECT',
    'GEOIP,PRIVATE,DIRECT,no-resolve',

    // 1. 低风控大流量 -> WARP：YouTube + Telegram + Google Play 商店下载 + 测速
    ...EXTRA_WARP_DOMAINS.map((d) => `DOMAIN-SUFFIX,${d},${WARP_GROUP}`),
    `GEOSITE,youtube,${WARP_GROUP}`,
    ...YOUTUBE_WARP_DOMAINS.map((d) => `DOMAIN-SUFFIX,${d},${WARP_GROUP}`),
    `GEOSITE,telegram,${WARP_GROUP}`,
    ...TELEGRAM_WARP_DOMAINS.map((d) => `DOMAIN-SUFFIX,${d},${WARP_GROUP}`),
    ...TELEGRAM_WARP_CIDRS.map((c) => `IP-CIDR,${c},${WARP_GROUP},no-resolve`),
    ...GOOGLE_PLAY_WARP_DOMAINS.map((d) => `DOMAIN-SUFFIX,${d},${WARP_GROUP}`),

    // 2. 其他所有海外站点（Facebook / Muse / AI / 推特 / Google 账号等）-> 干净 VPS
    `GEOSITE,geolocation-!cn,${VPS_GROUP}`,

    // 3. 国内域名与国内 IP 直连（GEOIP,CN 不加 no-resolve，避免国内 GGC IP 走代理超时）
    'GEOSITE,cn,DIRECT',
    'GEOIP,CN,DIRECT',

    // 4. 兜底走干净 VPS
    `MATCH,${VPS_GROUP}`,
  ];

  return config;
};
