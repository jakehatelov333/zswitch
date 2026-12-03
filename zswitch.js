#!/usr/bin/env node
/**
 * zswitch —— ZCode 多账号免登录切换
 *
 * 用法:
 *   zswitch save <名字>   把当前登录的账号保存为一个槽位(添加账号)
 *   zswitch <名字>        免登录切换到该账号(需先完全退出 ZCode)
 *   zswitch list          列出已保存的账号
 *   zswitch del <名字>    删除某个账号槽位
 *   zswitch help          显示帮助
 */
const fs = require('fs');
const path = require('path');
const { execSync } = require('child_process');

const HOME = process.env.USERPROFILE || process.env.HOME;
const V2 = path.join(HOME, '.zcode', 'v2');
const STORE = path.join(HOME, '.zcode', 'account-profiles');
const MARKER = path.join(STORE, '_current.txt');
// 跟着账号走的文件: 登录凭据 + 提供方/模型配置
const FILES = ['credentials.json', 'provider_config.json'];

const cmd = (process.argv[2] || 'help').toLowerCase();
const name = process.argv[3];

function ensureStore() { fs.mkdirSync(STORE, { recursive: true }); }
function slotDir(n) { return path.join(STORE, n); }
function validName(n) { return /^[A-Za-z0-9_\-\u4e00-\u9fa5]{1,32}$/.test(n); }

function zcodeRunning() {
  try {
    const out = execSync('tasklist /FI "IMAGENAME eq ZCode.exe" /NH', { encoding: 'utf8' });
    if (/zcode\.exe/i.test(out)) return true;
    const out2 = execSync('tasklist /FI "IMAGENAME eq zcode-runtime-host.exe" /NH', { encoding: 'utf8' });
    return /zcode-runtime-host\.exe/i.test(out2);
  } catch (e) { return false; }
}

// 凭据里的身份值是加密的(enc:v1:...), 改用 project-key-location 的 key 名(明文)提取标签:
// 形如 project-key-location:v1:%5B%22https%3A%2F%2Fapi.z.ai%22,%22zai%22,%22<组织ID>%22...%5D
function parseKeyLocations(c) {
  const out = [];
  for (const k of Object.keys(c)) {
    if (!k.startsWith('project-key-location:v1:')) continue;
    try {
      const arr = JSON.parse(decodeURIComponent(k.slice('project-key-location:v1:'.length)));
      if (Array.isArray(arr)) out.push({ host: String(arr[0] || ''), id: String(arr[2] || '') });
    } catch (e) {}
  }
  return out;
}

// 展示标签: 国际/国内 + 组织ID前8位, 不显示任何密钥
function labelFrom(file) {
  try {
    const c = JSON.parse(fs.readFileSync(file, 'utf8'));
    const locs = parseKeyLocations(c);
    const hosts = [...new Set(locs.map(l => l.host.replace(/^https?:\/\//, '')))];
    const ids = [...new Set(locs.map(l => l.id).filter(Boolean).map(i => '#' + i.slice(0, 8)))];
    if (!hosts.length) return '(身份已加密, 请用槽位名字区分)';
    return hosts.join('/') + (ids.length ? ' ' + ids.join(',') : '');
  } catch (e) { return '(读取失败)'; }
}

// 指纹: 用明文 key 集合判断两个文件是否同一账号
function fingerprintFrom(file) {
  try {
    const c = JSON.parse(fs.readFileSync(file, 'utf8'));
    return parseKeyLocations(c).map(l => l.host + '|' + l.id).sort().join(';;');
  } catch (e) { return ''; }
}

// 判断单个 host 属于国内版还是国际版
function editionOfHost(host) {
  return /bigmodel/i.test(host) ? '国内版' : '国际版';
}

// 当前登录的 oauth 提供方: 凭据里 oauth:zai|bigmodel:access_token 的 key 名,
// 明文、即时、准确 (setting.json 的 userId/endpointOrigin 都会滞后, 不可信)
function providerOf(credObj) {
  if (credObj['oauth:zai:access_token'] !== undefined) return 'zai';
  if (credObj['oauth:bigmodel:access_token'] !== undefined) return 'bigmodel';
  return '';
}
function editionOfProvider(p) { return p === 'bigmodel' ? '国内版' : p === 'zai' ? '国际版' : '未知'; }

// 读取凭据里当前登录令牌的指纹 (哈希前16位, 不暴露内容), 用于去重和同账号识别
function tokenFpFrom(file) {
  try {
    const c = JSON.parse(fs.readFileSync(file, 'utf8'));
    const p = providerOf(c);
    if (!p) return '';
    return p + ':' + require('crypto').createHash('sha256').update(String(c['oauth:' + p + ':access_token'])).digest('hex').slice(0, 16);
  } catch (e) { return ''; }
}

// 汇总账号元信息: 版本/用户ID/全部ID记录
// credFile: credentials.json 路径; live=true 时额外读 setting.json 的当前登录信息
function collectMeta(credFile, live) {
  const meta = { edition: '未知', userId: '', endpointOrigin: '', knownIds: [], provider: '' };
  try {
    const c = JSON.parse(fs.readFileSync(credFile, 'utf8'));
    const locs = parseKeyLocations(c);
    const seen = new Set();
    for (const l of locs) {
      if (!l.id || seen.has(l.id)) continue;
      seen.add(l.id);
      meta.knownIds.push({ edition: editionOfHost(l.host), id: l.id });
    }
    // 版本判定首选: 当前登录令牌的提供方 (最准确)
    meta.provider = providerOf(c);
    if (meta.provider) meta.edition = editionOfProvider(meta.provider);
  } catch (e) {}
  if (live) {
    try {
      const s = JSON.parse(fs.readFileSync(path.join(V2, 'setting.json'), 'utf8'));
      const dev = s.webRemoteControlRelayV2Device || {};
      meta.userId = String(dev.userId || '');
      meta.endpointOrigin = String(dev.endpointOrigin || '');
    } catch (e) {}
    // userId 可能滞后: 只有当它对应记录的版本与令牌提供方一致时才采信
    if (meta.userId && Array.isArray(meta.knownIds)) {
      const hit = meta.knownIds.find(k => k.id === meta.userId);
      if (!hit || (meta.provider && hit.edition !== editionOfProvider(meta.provider))) meta.userId = '';
    }
  }
  // 兜底: 提供方缺失时, 用 userId 反查记录 (仅当记录里只有一种版本时才可靠)
  if (!meta.provider) {
    if (meta.userId) {
      const hit = meta.knownIds.find(k => k.id === meta.userId);
      meta.edition = hit ? hit.edition : '未知';
    } else {
      const eds = [...new Set(meta.knownIds.map(k => k.edition))];
      meta.edition = eds.length === 1 ? eds[0] : '未知';
    }
  }
  return meta;
}

// 读取槽位的 meta.json (保存时写入), 没有则从槽位凭据现算
// 版本以槽位凭据里的 oauth 提供方实时判定为准, meta.json 里的旧值只作兜底
function slotMeta(n) {
  const mp = path.join(slotDir(n), 'meta.json');
  let m = null;
  try { m = JSON.parse(fs.readFileSync(mp, 'utf8').replace(/^\uFEFF/, '')); } catch (e) {}
  const credFile = path.join(slotDir(n), 'credentials.json');
  let liveEd = '';
  try {
    const c = JSON.parse(fs.readFileSync(credFile, 'utf8'));
    const p = providerOf(c);
    if (p) liveEd = editionOfProvider(p);
  } catch (e) {}
  if (!m) {
    m = collectMeta(credFile, false);
    m.name = n; m.savedAt = '';
  }
  if (liveEd) m.edition = liveEd;
  // userId 验证: 对应记录的版本必须与令牌提供方一致, 否则是滞后的脏数据, 清掉
  if (m.userId && Array.isArray(m.knownIds) && m.knownIds.length) {
    const hit = m.knownIds.find(k => k.id === m.userId);
    if (!hit || hit.edition !== m.edition) m.userId = '';
  }
  return m;
}

// 展示用的短ID: 优先已验证的用户ID; 没有则用令牌指纹(明确标注 t 前缀, 不是用户ID)
function shortIdOf(m, file) {
  if (m.userId) return '#' + m.userId.slice(0, 8);
  const fp = tokenFpFrom(file);
  if (fp) return '#t' + fp.split(':')[1].slice(0, 8);
  return '#—';
}

// 把当前登录状态(v2 下的账号文件)复制到某个槽位目录
function snapshotTo(dir) {
  fs.mkdirSync(dir, { recursive: true });
  let any = false;
  for (const f of FILES) {
    const src = path.join(V2, f);
    if (fs.existsSync(src)) { fs.copyFileSync(src, path.join(dir, f)); any = true; }
  }
  const setSrc = path.join(V2, 'setting.json');
  if (fs.existsSync(setSrc)) {
    try {
      const s = JSON.parse(fs.readFileSync(setSrc, 'utf8'));
      // 设备注册必须属于本槽位凭据对应的账号 (userId 一致) 才存档, 否则切换后会写错账号的注册
      const dev = s.webRemoteControlRelayV2Device;
      const credNow = JSON.parse(fs.readFileSync(path.join(dir, 'credentials.json'), 'utf8'));
      const locs = parseKeyLocations(credNow).map(l => l.id);
      const uid = String((dev || {}).userId || '');
      if (dev !== undefined && uid && locs.includes(uid)) {
        fs.writeFileSync(path.join(dir, 'setting-device.json'), JSON.stringify(s.webRemoteControlRelayV2Device, null, 2), 'utf8');
      } else {
        try { fs.unlinkSync(path.join(dir, 'setting-device.json')); } catch (e) {}
      }
    } catch (e) {}
  }
  return any;
}

// 把槽位对应的中继设备注册写回 setting.json (有存档用存档, 没有则移除让 ZCode 重新登记)
function applyDeviceRegistration(dir) {
  const setPath = path.join(V2, 'setting.json');
  if (!fs.existsSync(setPath)) return;
  try {
    const s = JSON.parse(fs.readFileSync(setPath, 'utf8'));
    const devFile = path.join(dir, 'setting-device.json');
    if (fs.existsSync(devFile)) {
      s.webRemoteControlRelayV2Device = JSON.parse(fs.readFileSync(devFile, 'utf8'));
      console.log('(已写入该账号的中继设备注册)');
    } else if (s.webRemoteControlRelayV2Device !== undefined) {
      delete s.webRemoteControlRelayV2Device;
      console.log('(该槽位无设备注册存档, 已移除当前注册, ZCode 启动后会重新登记)');
    }
    fs.writeFileSync(setPath, JSON.stringify(s, null, 2), 'utf8');
  } catch (e) {
    console.log('(setting.json 设备注册处理失败: ' + e.message + ')');
  }
}

function currentSlot() {
  try { return fs.readFileSync(MARKER, 'utf8').trim(); } catch (e) { return ''; }
}

function listSlots() {
  ensureStore();
  return fs.readdirSync(STORE)
    .filter(d => fs.statSync(path.join(STORE, d)).isDirectory() && !d.startsWith('_'))
    .sort();
}

function help() {
  console.log([
    '',
    'ZCode 多账号免登录切换',
    '',
    '  首次录入账号:  在 ZCode 里登录账号A -> 运行  zswitch save',
    '                 再登录账号B   -> 运行  zswitch save   (名字可不填, 自动编号; 数量不限)',
    '',
    '  zswitch list          列出所有已保存的账号, 显示 国内/国际版 (* 为当前)',
    '  zswitch <名字>        免登录切换到该账号 (必须先完全退出 ZCode)',
    '  zswitch save [名字]   保存/更新当前登录账号到槽位, 不填名字自动编号',
    '  zswitch info <名字>   查看详情: 版本/用户ID/保存时间',
    '  zswitch rename 旧 新  给账号改名',
    '  zswitch del <名字>    删除槽位',
    '',
    '  槽位存放于: ' + STORE,
    ''
  ].join('\n'));
}

// 自动起名: 账号1, 账号2, ... 跳过已占用的
function autoName() {
  const slots = listSlots();
  let i = 1;
  while (slots.includes('账号' + i)) i++;
  return '账号' + i;
}

function doList() {
  const slots = listSlots();
  if (!slots.length) { console.log('还没有保存任何账号。先用 zswitch save 保存当前登录的账号。'); return; }
  const cur = currentSlot();
  console.log('已保存的账号:');
  for (const s of slots) {
    const m = slotMeta(s);
    const mark = s === cur ? ' *' : '  ';
    console.log(`${mark} ${s}  [${m.edition}]  ${shortIdOf(m, path.join(STORE, s, 'credentials.json'))}`);
  }
}

function doInfo() {
  if (!name) { console.log('用法: zswitch info <名字>'); return; }
  if (!fs.existsSync(slotDir(name))) { console.log(`槽位 [${name}] 不存在。`); return; }
  const m = slotMeta(name);
  const credFile = path.join(STORE, name, 'credentials.json');
  console.log(`槽位: ${name}${name === currentSlot() ? '  (当前)' : ''}`);
  console.log(`版本: ${m.edition}`);
  if (m.userId) console.log(`用户ID: #${m.userId}`);
  else console.log(`令牌指纹: #t${(tokenFpFrom(credFile).split(':')[1]) || '—'}`);
  if (m.savedAt) console.log(`保存于: ${String(m.savedAt).replace('T', ' ').slice(0, 19)}`);
}

function doRename() {
  const nu = process.argv[4];
  if (!name || !nu) { console.log('用法: zswitch rename <旧名字> <新名字>'); return; }
  if (!validName(nu) || nu.startsWith('_')) { console.log('新名字不合法'); return; }
  const oldDir = slotDir(name);
  if (!fs.existsSync(oldDir)) { console.log(`槽位 [${name}] 不存在。`); return; }
  if (fs.existsSync(slotDir(nu))) { console.log(`名字 [${nu}] 已被占用。`); return; }
  fs.renameSync(oldDir, slotDir(nu));
  const mp = path.join(slotDir(nu), 'meta.json');
  if (fs.existsSync(mp)) {
    try {
      const m = JSON.parse(fs.readFileSync(mp, 'utf8'));
      m.name = nu;
      fs.writeFileSync(mp, JSON.stringify(m, null, 2), 'utf8');
    } catch (e) {}
  }
  if (currentSlot() === name) fs.writeFileSync(MARKER, nu, 'utf8');
  console.log(`已把 [${name}] 重命名为 [${nu}]。`);
}

function doSave() {
  let nm = name;
  if (!nm) {
    nm = autoName();
    console.log(`(未填名字, 自动命名为 [${nm}])`);
  }
  if (!validName(nm) || nm.startsWith('_')) { console.log('名字不合法: 只能含中文/字母/数字/_-, 最长32, 不以_开头'); return; }
  ensureStore();
  const cred = path.join(V2, 'credentials.json');
  if (!fs.existsSync(cred)) { console.log('错误: 当前没有登录任何账号, 无可保存。'); return; }
  // 去重: 当前登录令牌与某个已有槽位相同 => 同一账号, 拒绝重复保存 (同名槽位除外 = 更新)
  const liveFp = tokenFpFrom(cred);
  if (liveFp) {
    for (const s of listSlots()) {
      if (s === nm) continue; // 同名 = 更新该槽位, 放行
      if (tokenFpFrom(path.join(STORE, s, 'credentials.json')) === liveFp) {
        console.log(`拒绝保存: 当前登录与已有槽位 [${s}] 是同一个账号(令牌指纹相同)。`);
        console.log(`同一账号只需保存一次; 想更新它的凭据请直接保存到 [${s}], 想改名用 zswitch rename。`);
        return;
      }
    }
  }
  snapshotTo(slotDir(nm));
  // 保存账号元信息: 国内/国际版 + 用户ID + 登录端点
  const meta = collectMeta(cred, true);
  meta.name = nm;
  meta.savedAt = new Date().toISOString();
  fs.writeFileSync(path.join(slotDir(nm), 'meta.json'), JSON.stringify(meta, null, 2), 'utf8');
  fs.writeFileSync(MARKER, nm, 'utf8');
  console.log(`已保存当前账号到槽位 [${nm}]: [${meta.edition}] ${meta.userId || '(用户ID未记录)'}`);
  for (const k of meta.knownIds) console.log(`   记录: ${k.edition} ${k.id}`);
}

function doDel() {
  if (!name || !validName(name)) { console.log('用法: zswitch del <名字>'); return; }
  const dir = slotDir(name);
  if (!fs.existsSync(dir)) { console.log(`槽位 [${name}] 不存在。`); return; }
  try {
    for (const f of [...FILES, 'meta.json']) {
      const p = path.join(dir, f);
      if (fs.existsSync(p)) fs.unlinkSync(p);
    }
    fs.rmdirSync(dir);
  } catch (e) {
    console.log(`槽位内还有其他文件或文件被占用, 未自动删除, 请手动处理: ${dir}`);
    return;
  }
  if (currentSlot() === name) { try { fs.unlinkSync(MARKER); } catch (e) {} }
  console.log(`已删除槽位 [${name}]。`);
}

// 无条件备份当前登录状态(切换前调用, 保证任何情况都不丢数据)
// oldSlotName 不为空时, 同时把该槽位即将被覆盖的旧数据也一并备份
function autoBackupCurrent(oldSlotName) {
  const dir = path.join(STORE, '_autobackup-' + Date.now());
  const ok = snapshotTo(dir);
  if (ok && oldSlotName) {
    const old = slotDir(oldSlotName);
    const stash = path.join(dir, 'slot-' + oldSlotName);
    fs.mkdirSync(stash, { recursive: true });
    for (const f of FILES) {
      const src = path.join(old, f);
      if (fs.existsSync(src)) fs.copyFileSync(src, path.join(stash, f));
    }
  }
  if (ok) console.log(`(切换前的状态已备份到: ${path.basename(dir)})`);
  return ok;
}

// 当前登录账号的用户ID (setting.json 明文存储; 令牌会轮换, 用户ID才是稳定身份)
function liveUserId() {
  try {
    const s = JSON.parse(fs.readFileSync(path.join(V2, 'setting.json'), 'utf8'));
    return String((s.webRemoteControlRelayV2Device || {}).userId || '');
  } catch (e) { return ''; }
}

function doUse(target) {
  const nm = target || name;
  if (!nm || !validName(nm)) { console.log('用法: zswitch <名字>    例如: zswitch 国际1'); return; }
  const dir = slotDir(nm);
  if (!fs.existsSync(path.join(dir, 'credentials.json'))) {
    console.log(`槽位 [${name}] 不存在或没有凭据。用 zswitch list 查看; 新账号先登录再 zswitch save ${name}`);
    return;
  }
  if (zcodeRunning()) {
    console.log('检测到 ZCode 正在运行 (含后台组件 zcode-runtime-host)。');
    console.log('请先【完全退出 ZCode】(托盘图标也要退出; 若仍有残留, 在任务管理器结束 zcode-runtime-host), 再运行切换,');
    console.log('否则 ZCode 退出时会把内存里的旧凭据写回去, 覆盖你换好的文件。');
    return;
  }
  ensureStore();
  const cur = currentSlot();
  const liveCred = path.join(V2, 'credentials.json');
  if (fs.existsSync(liveCred)) {
    autoBackupCurrent(cur && cur !== name ? cur : null);
    if (cur && cur !== name && fs.existsSync(path.join(STORE, cur, 'credentials.json'))) {
      const liveFp = tokenFpFrom(liveCred);
      const slotFp = tokenFpFrom(path.join(STORE, cur, 'credentials.json'));
      if (liveFp && liveFp === slotFp) {
        snapshotTo(slotDir(cur));
        console.log(`(已把当前账号的最新状态存回 [${cur}])`);
      } else {
        // 令牌不同: 可能是 ZCode 自动续期(同一账号), 也可能是手动换了登录。
        // 指纹随轮换变化不可靠, 用用户ID判断身份
        const uid = liveUserId();
        const m = slotMeta(cur);
        if (uid && m.userId && uid === m.userId) {
          snapshotTo(slotDir(cur));
          console.log(`(检测到令牌已自动续期, 已把最新状态存回 [${cur}])`);
        } else {
          console.log(`注意: 当前登录与 [${cur}] 的令牌不同且身份无法自动确认, 未回写该槽位。`);
          console.log(`如果当前登录就是 [${cur}] 这个账号, 请运行: zswitch save ${cur} (更新它的令牌)`);
        }
      }
    }
  }
  // 还原目标槽位
  for (const f of FILES) {
    const src = path.join(dir, f);
    if (fs.existsSync(src)) fs.copyFileSync(src, path.join(V2, f));
  }
  applyDeviceRegistration(dir);
  fs.writeFileSync(MARKER, nm, 'utf8');
  try { Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 2500); } catch (e) {}
  const after = tokenFpFrom(liveCred);
  const slotFp2 = tokenFpFrom(path.join(dir, 'credentials.json'));
  if (after && slotFp2 && after !== slotFp2) {
    console.log('⚠ 警告: 切换后凭据又被其他进程改写了!');
    console.log('  说明有 ZCode 后台组件仍在运行 (如 zcode-runtime-host), 请在任务管理器结束它们后重试。');
  } else {
    console.log(`已切换到 [${nm}]: ${labelFrom(liveCred)}`);
    console.log('现在可以启动 ZCode 了。');
  }
}

switch (cmd) {
  case 'list': case 'ls': doList(); break;
  case 'save': case 'add': doSave(); break;
  case 'del': case 'delete': case 'rm': doDel(); break;
  case 'use': case 'switch': doUse(); break;
  case 'info': doInfo(); break;
  case 'rename': doRename(); break;
  case 'help': case '-h': case '--help': help(); break;
  default:
    // zswitch 名字 直接切换
    doUse(cmd);
}
