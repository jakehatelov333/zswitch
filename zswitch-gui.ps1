# zswitch-gui.ps1 —— ZCode 多账号切换 (图形界面版, 双击 zswitch-gui.cmd 启动)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName Microsoft.VisualBasic

# 单实例保护: 已有实例运行时, 把它的窗口带到前台然后退出
# (ZSWITCH_GUI_NOTLAUNCH=1 的构建自检模式不受限制, 仍可随时验证)
if ($env:ZSWITCH_GUI_NOTLAUNCH -ne '1') {
  $script:SingletonMutex = $null
  $createdNew = $false
  try { $script:SingletonMutex = [System.Threading.Mutex]::new($true, 'Local\zswitch-gui-singleton', [ref]$createdNew) } catch { $createdNew = $false }
  if (-not $createdNew) {
    if ($script:SingletonMutex) { $script:SingletonMutex.Dispose() }
    if (-not ('NativeWin32' -as [type])) {
      Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class NativeWin32 {
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern void SwitchToThisWindow(IntPtr hWnd, bool fAltTab);
}
'@
    }
    $prev = Get-Process | Where-Object { $_.MainWindowTitle -eq 'ZCode 多账号切换' } | Select-Object -First 1
    if ($prev -and $prev.MainWindowHandle -ne [IntPtr]::Zero) {
      [NativeWin32]::ShowWindow($prev.MainWindowHandle, 9) | Out-Null
      [NativeWin32]::SwitchToThisWindow($prev.MainWindowHandle, $true)
    }
    exit 0
  }
}

$V2     = Join-Path $env:USERPROFILE '.zcode\v2'
$STORE  = Join-Path $env:USERPROFILE '.zcode\account-profiles'
$MARKER = Join-Path $STORE '_current.txt'
$FILES  = @('credentials.json', 'provider_config.json')

# 性能缓存: 按 (文件时间戳+大小) 失效, 避免每次 UI 事件/定时器都重读重解析 JSON 导致卡顿
$script:FpCache     = @{}
$script:MetaCache   = @{}
$script:StatusStamp = ''
$script:StatusNote  = $null
$script:PostSwitch  = $null
$script:VerifyTimer = $null

function Color($hex) {
  [Windows.Media.SolidColorBrush]([Windows.Media.ColorConverter]::ConvertFromString($hex))
}
function EditionColor($ed) {
  if ($ed -eq '国际版') { return (Color '#89b4fa') }
  if ($ed -eq '国内版') { return (Color '#f9e2af') }
  return (Color '#9399b2')
}

function Ensure-Store {
  if (-not (Test-Path $STORE)) { New-Item -ItemType Directory -Path $STORE -Force | Out-Null }
}

function Get-CurrentSlot {
  if (Test-Path $MARKER) { (Get-Content $MARKER -Raw -Encoding UTF8).Trim() } else { '' }
}

function Test-ZcodeRunning {
  if (Get-Process -Name 'ZCode' -ErrorAction SilentlyContinue) { return $true }
  return [bool](Get-Process -Name 'zcode-runtime-host' -ErrorAction SilentlyContinue)
}

# 凭据 key 名是明文, 含 host + 账号/组织ID; 身份值本身是加密的
function Get-Locations($file) {
  $result = @()
  try {
    $json = Get-Content $file -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($p in $json.PSObject.Properties) {
      if ($p.Name -like 'project-key-location:v1:*') {
        try {
          $enc = $p.Name.Substring('project-key-location:v1:'.Length)
          $dec = [System.Uri]::UnescapeDataString($enc) | ConvertFrom-Json
          $result += [pscustomobject]@{ host = [string]$dec[0]; id = [string]$dec[2] }
        } catch { }
      }
    }
  } catch { }
  return @($result)
}

function Get-EditionOfHost($hostName) {
  if ($hostName -match 'bigmodel') { return '国内版' } else { return '国际版' }
}

# 当前登录的 oauth 提供方: 凭据里 oauth:zai|bigmodel:access_token 的 key 名,
# 明文、即时、准确 (setting.json 的 userId/endpointOrigin 都会滞后, 不可信)
function Get-Provider($credObj) {
  if ($credObj.PSObject.Properties['oauth:zai:access_token']) { return 'zai' }
  if ($credObj.PSObject.Properties['oauth:bigmodel:access_token']) { return 'bigmodel' }
  return ''
}
function Get-EditionOfProvider($p) {
  if ($p -eq 'bigmodel') { return '国内版' } elseif ($p -eq 'zai') { return '国际版' } else { return '未知' }
}

# 读取凭据里当前登录令牌的指纹 (sha256 前16位, 不暴露内容), 用于去重和同账号识别
function Get-TokenFp($file) {
  try {
    if (-not (Test-Path -LiteralPath $file)) { return '' }
    $fi = Get-Item -LiteralPath $file
    $stamp = "$($fi.LastWriteTimeUtc.Ticks):$($fi.Length)"
    $cached = $script:FpCache[$file]
    if ($cached -and $cached.Stamp -eq $stamp) { return $cached.Value }
    $c = Get-Content $file -Raw -Encoding UTF8 | ConvertFrom-Json
    $p = Get-Provider $c
    if (-not $p) { return '' }
    $bytes = [Text.Encoding]::UTF8.GetBytes([string]$c."oauth:$($p):access_token")
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hex = -join ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') })
    $fp = $p + ':' + $hex.Substring(0, 16)
    $script:FpCache[$file] = @{ Stamp = $stamp; Value = $fp }
    return $fp
  } catch { return '' }
}

# 汇总元信息: 版本/当前用户ID/全部ID记录
function Get-CollectMeta($credFile, $live) {
  $meta = [pscustomobject]@{ edition = '未知'; userId = ''; endpointOrigin = ''; knownIds = @(); provider = '' }
  $ids = New-Object System.Collections.ArrayList
  $prov = ''
  try {
    $c = Get-Content $credFile -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($l in (Get-Locations $credFile)) {
      if ($l.id -and -not ($ids | Where-Object { $_.id -eq $l.id })) {
        [void]$ids.Add([pscustomobject]@{ edition = (Get-EditionOfHost $l.host); id = $l.id })
      }
    }
    # 版本判定首选: 当前登录令牌的提供方 (最准确)
    $prov = Get-Provider $c
    if ($prov) { $meta.edition = Get-EditionOfProvider $prov }
  } catch { }
  $meta.knownIds = @($ids)
  $meta.provider = $prov
  if ($live) {
    try {
      $s = Get-Content (Join-Path $V2 'setting.json') -Raw -Encoding UTF8 | ConvertFrom-Json
      $dev = $s.webRemoteControlRelayV2Device
      if ($dev) {
        $meta.userId = [string]$dev.userId
        $meta.endpointOrigin = [string]$dev.endpointOrigin
      }
    } catch { }
    # userId 可能滞后: 只有当它对应记录的版本与令牌提供方一致时才采信
    if ($meta.userId) {
      $hit = @($meta.knownIds | Where-Object { $_.id -eq $meta.userId }) | Select-Object -First 1
      if (-not $hit -or ($prov -and $hit.edition -ne (Get-EditionOfProvider $prov))) { $meta.userId = '' }
    }
  }
  # 兜底: 提供方缺失时, 用 userId 反查记录 (仅当记录里只有一种版本时才可靠)
  if (-not $prov) {
    if ($meta.userId) {
      $hit = @($meta.knownIds | Where-Object { $_.id -eq $meta.userId }) | Select-Object -First 1
      if ($hit) { $meta.edition = $hit.edition } else { $meta.edition = '未知' }
    } else {
      $eds = @($meta.knownIds | ForEach-Object { $_.edition } | Sort-Object -Unique)
      if ($eds.Count -eq 1) { $meta.edition = $eds[0] } else { $meta.edition = '未知' }
    }
  }
  return $meta
}

# 读取槽位 meta.json, 没有则从槽位凭据现算
# 版本以槽位凭据里的 oauth 提供方实时判定为准, meta.json 里的旧值只作兜底
function Get-SlotMeta($name) {
  $slotDir = Join-Path $STORE $name
  $mp = Join-Path $slotDir 'meta.json'
  $m = $null
  if (Test-Path $mp) {
    try { $m = Get-Content $mp -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
  }
  $credFile = Join-Path $slotDir 'credentials.json'
  $stamp = ''
  foreach ($p in @($mp, $credFile)) {
    if (Test-Path -LiteralPath $p) { $fi = Get-Item -LiteralPath $p; $stamp += "$($fi.LastWriteTimeUtc.Ticks):$($fi.Length)|" } else { $stamp += '-|' }
  }
  $cached = $script:MetaCache[$name]
  if ($cached -and $cached.Stamp -eq $stamp) { return $cached.Meta }
  $liveEd = ''
  try {
    $c = Get-Content $credFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $p = Get-Provider $c
    if ($p) { $liveEd = Get-EditionOfProvider $p }
  } catch { }
  if (-not $m) {
    $m = Get-CollectMeta $credFile $false
    $m | Add-Member -NotePropertyName name -NotePropertyValue $name -Force
    $m | Add-Member -NotePropertyName savedAt -NotePropertyValue '' -Force
  }
  if ($liveEd -ne '未知' -and $liveEd) { $m.edition = $liveEd }
  # userId 验证: 对应记录的版本必须与令牌提供方一致, 否则是滞后的脏数据, 清掉
  if ($m.userId -and @($m.knownIds).Count) {
    $hit = @($m.knownIds | Where-Object { $_.id -eq $m.userId }) | Select-Object -First 1
    if (-not $hit -or $hit.edition -ne $m.edition) { $m.userId = '' }
  }
  $script:MetaCache[$name] = @{ Stamp = $stamp; Meta = $m }
  return $m
}

# 展示用的短ID: 优先已验证的用户ID; 没有则用令牌指纹(明确标注 t 前缀, 不是用户ID)
function Get-ShortId($m, $credFile) {
  if ($m.userId) { return '#' + $m.userId.Substring(0, [Math]::Min(8, $m.userId.Length)) }
  $fp = Get-TokenFp $credFile
  if ($fp) { return '#t' + ($fp.Split(':')[1]).Substring(0, 8) }
  return '#—'
}

function Get-Fingerprint($file) {
  $locs = @(Get-Locations $file)
  return @($locs | ForEach-Object { $_.host + '|' + $_.id } | Sort-Object) -join ';;'
}

function Get-SlotNames {
  Ensure-Store
  return @(Get-ChildItem -Path $STORE -Directory | Where-Object { $_.Name -notlike '_*' } | ForEach-Object { $_.Name } | Sort-Object)
}

# 自动起名: 账号1, 账号2, ... 跳过已占用的
function Get-AutoName {
  $existing = Get-SlotNames
  $i = 1
  while ($existing -contains ('账号' + $i)) { $i++ }
  return '账号' + $i
}

function Copy-StateTo($dir) {
  New-Item -ItemType Directory -Path $dir -Force | Out-Null
  $any = $false
  foreach ($f in $FILES) {
    $src = Join-Path $V2 $f
    if (Test-Path $src) { Copy-Item $src (Join-Path $dir $f) -Force; $any = $true }
  }
  $setSrc = Join-Path $V2 'setting.json'
  if (Test-Path $setSrc) {
    try {
      $s = Get-Content $setSrc -Raw -Encoding UTF8 | ConvertFrom-Json
      # 设备注册必须属于本槽位凭据对应的账号 (userId 一致) 才存档, 否则切换后会写错账号的注册
      $dev = $s.webRemoteControlRelayV2Device
      $credNow = Get-Content (Join-Path $dir 'credentials.json') -Raw -Encoding UTF8 | ConvertFrom-Json
      $locIds = @(Get-Locations (Join-Path $dir 'credentials.json') | ForEach-Object { $_.id })
      $uid = ''
      if ($dev) { $uid = [string]$dev.userId }
      if ($null -ne $dev -and $uid -and ($locIds -contains $uid)) {
        $s.webRemoteControlRelayV2Device | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $dir 'setting-device.json') -Encoding UTF8
      } else {
        if (Test-Path (Join-Path $dir 'setting-device.json')) { Remove-Item -LiteralPath (Join-Path $dir 'setting-device.json') }
      }
    } catch { }
  }
  return $any
}

# 把槽位对应的中继设备注册写回 setting.json (有存档用存档, 没有则移除让 ZCode 重新登记)
function Write-DeviceRegistration($slotDir) {
  $setPath = Join-Path $V2 'setting.json'
  if (-not (Test-Path $setPath)) { return }
  try {
    $s = Get-Content $setPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $devFile = Join-Path $slotDir 'setting-device.json'
    if (Test-Path $devFile) {
      $dev = Get-Content $devFile -Raw -Encoding UTF8 | ConvertFrom-Json
      $s | Add-Member -NotePropertyName webRemoteControlRelayV2Device -NotePropertyValue $dev -Force
      Write-Log '已写入该账号的中继设备注册'
    } elseif ($s.PSObject.Properties['webRemoteControlRelayV2Device']) {
      $s.PSObject.Properties.Remove('webRemoteControlRelayV2Device')
      Write-Log '该槽位无设备注册存档, 已移除当前注册 (ZCode 启动后会重新登记)'
    }
    $s | ConvertTo-Json -Depth 10 | Set-Content $setPath -Encoding UTF8
  } catch {
    Write-Log "setting.json 设备注册处理失败: $($_.Exception.Message)"
  }
}

# 无条件备份当前登录状态; oldSlot 不为空时把该槽位将被覆盖的旧数据也备份
function Backup-Current($oldSlot) {
  $dir = Join-Path $STORE ('_autobackup-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
  $ok = Copy-StateTo $dir
  if ($ok -and $oldSlot) {
    $stash = Join-Path $dir ('slot-' + $oldSlot)
    New-Item -ItemType Directory -Path $stash -Force | Out-Null
    foreach ($f in $FILES) {
      $src = Join-Path (Join-Path $STORE $oldSlot) $f
      if (Test-Path $src) { Copy-Item $src (Join-Path $stash $f) -Force }
    }
  }
  return $dir
}

function Write-Log($msg) {
  $stamp = Get-Date -Format 'HH:mm:ss'
  if ($script:LogBox) {
    $script:LogBox.AppendText("[$stamp] $msg`r`n")
    $script:LogBox.ScrollToEnd()
  } else {
    Write-Output "[$stamp] $msg"
  }
}

function Save-Current($name) {
  if (-not $name) { Write-Log '请先在输入框填写账号名'; return $false }
  if ($name.StartsWith('_')) { Write-Log '名字不能以 _ 开头(系统保留)'; return $false }
  if (-not ($name -match '^[A-Za-z0-9_\-一-龥]{1,32}$')) { Write-Log '名字不合法: 只能含中文/字母/数字/_-, 最长32字'; return $false }
  $liveCred = Join-Path $V2 'credentials.json'
  if (-not (Test-Path $liveCred)) { Write-Log '当前没有登录任何账号, 无可保存'; return $false }
  # 去重: 当前登录令牌与某个已有槽位相同 => 同一账号, 拒绝重复保存 (同名槽位除外 = 更新)
  $liveFp = Get-TokenFp $liveCred
  if ($liveFp) {
    foreach ($s in (Get-SlotNames)) {
      if ($s -eq $name) { continue }
      if ((Get-TokenFp (Join-Path (Join-Path $STORE $s) 'credentials.json')) -eq $liveFp) {
        Write-Log "拒绝保存: 当前登录与 [$s] 是同一个账号。同一账号只需保存一次"
        return $false
      }
    }
  }
  try {
    [void](Copy-StateTo (Join-Path $STORE $name))
    # 写元信息: 国内/国际版 + 用户ID
    $meta = Get-CollectMeta $liveCred $true
    $meta | Add-Member -NotePropertyName name -NotePropertyValue $name -Force
    $meta | Add-Member -NotePropertyName savedAt -NotePropertyValue (Get-Date -Format 'yyyy-MM-dd HH:mm') -Force
    $meta | ConvertTo-Json -Depth 5 | Set-Content (Join-Path (Join-Path $STORE $name) 'meta.json') -Encoding UTF8
    Set-Content -Path $MARKER -Value $name -Encoding UTF8
    Write-Log "已保存 [$name] : [$($meta.edition)] $($meta.userId)"
    return $true
  } catch {
    Write-Log "保存失败: $($_.Exception.Message)"
    return $false
  }
}

function Rename-Slot($old, $new) {
  if (-not ($new -match '^[A-Za-z0-9_\-一-龥]{1,32}$')) { Write-Log '新名字不合法: 只能含中文/字母/数字/_-, 最长32字'; return $false }
  if ($new.StartsWith('_')) { Write-Log '名字不能以 _ 开头'; return $false }
  $oldDir = Join-Path $STORE $old
  if (-not (Test-Path $oldDir)) { Write-Log "槽位 [$old] 不存在"; return $false }
  if (Test-Path (Join-Path $STORE $new)) { Write-Log "名字 [$new] 已被占用"; return $false }
  try {
    Rename-Item $oldDir $new
    if ((Get-CurrentSlot) -eq $old) { Set-Content -Path $MARKER -Value $new -Encoding UTF8 }
    $mp = Join-Path (Join-Path $STORE $new) 'meta.json'
    if (Test-Path $mp) {
      $m = Get-Content $mp -Raw -Encoding UTF8 | ConvertFrom-Json
      $m.name = $new
      $m | ConvertTo-Json -Depth 5 | Set-Content $mp -Encoding UTF8
    }
    Write-Log "已把 [$old] 改名为 [$new]"
    return $true
  } catch {
    Write-Log "改名失败: $($_.Exception.Message)"
    return $false
  }
}

# 当前登录账号的用户ID (setting.json 明文存储; 令牌会轮换, 用户ID才是稳定身份)
function Get-LiveUserId {
  try {
    $s = Get-Content (Join-Path $V2 'setting.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    return [string]($s.webRemoteControlRelayV2Device.userId)
  } catch { return '' }
}

# 按已验证用户ID反查当前实际登录身份对应的槽位名 (匹配不到返回空)
function Get-LiveIdentitySlot {
  $uid = Get-LiveUserId
  if (-not $uid) { return '' }
  foreach ($s in (Get-SlotNames)) {
    $m = Get-SlotMeta $s
    if ($m.userId -and $m.userId -eq $uid) { return $s }
  }
  return ''
}

# 当前标记与实际登录身份是否不符: 不符返回提示文本, 一致或无法判定返回空
# 结果按相关文件时间戳缓存, 文件没变就不重算 (状态栏每 2 秒轮询, 不缓存会卡 UI)
function Get-MarkerMismatchNote {
  $stamp = ''
  foreach ($p in @($MARKER, (Join-Path $V2 'credentials.json'), (Join-Path $V2 'setting.json'))) {
    if (Test-Path -LiteralPath $p) { $fi = Get-Item -LiteralPath $p; $stamp += "$($fi.LastWriteTimeUtc.Ticks):$($fi.Length)|" } else { $stamp += '-|' }
  }
  if ($script:StatusStamp -eq $stamp -and $null -ne $script:StatusNote) { return $script:StatusNote }
  $note = ''
  $cur = Get-CurrentSlot
  if ($cur) {
    if (-not (Test-Path (Join-Path $STORE $cur))) { $note = "标记 [$cur] 已不存在" }
    else {
      $liveCred = Join-Path $V2 'credentials.json'
      if (Test-Path $liveCred) {
        $liveFp = Get-TokenFp $liveCred
        $curFp = Get-TokenFp (Join-Path (Join-Path $STORE $cur) 'credentials.json')
        if (-not ($liveFp -and $curFp -and $liveFp -eq $curFp)) {
          $liveUid = Get-LiveUserId
          $m = Get-SlotMeta $cur
          if ($liveUid -and $m.userId -and $liveUid -ne $m.userId) {
            $owner = Get-LiveIdentitySlot
            if ($owner) { $note = "标记 [$cur] ≠ 当前登录 [$owner]" }
            else { $note = "标记 [$cur] ≠ 当前登录身份 (#" + $liveUid.Substring(0, [Math]::Min(8, $liveUid.Length)) + ")" }
          }
        }
      }
    }
  }
  $script:StatusStamp = $stamp
  $script:StatusNote = $note
  return $note
}

function Switch-To($name) {
  if (-not $name) { Write-Log '请先在列表中选择一个账号'; return $false }
  $slotCred = Join-Path (Join-Path $STORE $name) 'credentials.json'
  if (-not (Test-Path $slotCred)) { Write-Log "槽位 [$name] 不存在, 无法切换"; return $false }
  if (Test-ZcodeRunning) { Write-Log 'ZCode 正在运行 — 请先完全退出(托盘图标也要退出)再切换'; return $false }
  Ensure-Store
  $cur = Get-CurrentSlot
  $liveCred = Join-Path $V2 'credentials.json'
  try {
    if (Test-Path $liveCred) {
      $bdir = Backup-Current ($(if ($cur -and $cur -ne $name) { $cur } else { $null }))
      Write-Log "切换前状态已备份: $(Split-Path $bdir -Leaf)"
      $liveFp = Get-TokenFp $liveCred
      $curCred = Join-Path (Join-Path $STORE $cur) 'credentials.json'
      if ($cur -and $cur -ne $name -and (Test-Path $curCred)) {
        $slotFp = Get-TokenFp $curCred
        if ($liveFp -and $liveFp -eq $slotFp) {
          [void](Copy-StateTo (Join-Path $STORE $cur))
          Write-Log "已把当前账号最新状态存回 [$cur]"
        } else {
          # 令牌不同: 可能是 ZCode 自动续期(同一账号), 也可能是手动换了登录。
          # 指纹随轮换变化不可靠, 用用户ID判断身份; 无法确认时问用户
          $liveUid = Get-LiveUserId
          $m = Get-SlotMeta $cur
          if ($liveUid -and $m.userId -and $liveUid -eq $m.userId) {
            [void](Copy-StateTo (Join-Path $STORE $cur))
            Write-Log "检测到令牌已自动续期, 已把最新状态存回 [$cur]"
          } else {
            $r = [Windows.MessageBox]::Show("当前登录与 [$cur] 的令牌不同, 无法自动确认是否同一个账号。`n`n【是】= 把最新登录状态存回 [$cur]`n【否】= 不回写(当前状态已自动备份)", '回写确认', 'YesNo', 'Question')
            if ($r -eq 'Yes') {
              [void](Copy-StateTo (Join-Path $STORE $cur))
              Write-Log "已把当前登录状态存回 [$cur]"
            } else {
              Write-Log "未回写 [$cur]。如当前登录就是该账号, 填其名字后点「保存当前账号」即可更新"
            }
          }
        }
      }
    }
    foreach ($f in $FILES) {
      $src = Join-Path (Join-Path $STORE $name) $f
      if (Test-Path $src) { Copy-Item $src (Join-Path $V2 $f) -Force }
    }
    Write-DeviceRegistration (Join-Path $STORE $name)
    Set-Content -Path $MARKER -Value $name -Encoding UTF8
    Write-Log "已切换到 [$name]"
    $script:PostSwitch = @{ Slot = $name; SlotFp = (Get-TokenFp (Join-Path (Join-Path $STORE $name) 'credentials.json')); Left = 3 }
    if (-not $script:VerifyTimer) {
      $script:VerifyTimer = New-Object System.Windows.Threading.DispatcherTimer
      $script:VerifyTimer.Interval = [TimeSpan]::FromSeconds(1)
      $script:VerifyTimer.Add_Tick({
        $ps = $script:PostSwitch
        if (-not $ps) { $script:VerifyTimer.Stop(); return }
        $ps.Left--
        $lf = Get-TokenFp (Join-Path $V2 'credentials.json')
        if ($ps.SlotFp -and $lf -and $lf -ne $ps.SlotFp) {
          Write-Log '⚠ 切换后凭据又被其他进程改写 — 有 ZCode 后台组件未退出, 请在任务管理器结束后重试'
          $script:PostSwitch = $null
          $script:VerifyTimer.Stop()
          Refresh-List; Update-Status
          return
        }
        if ($ps.Left -le 0) {
          Write-Log '✓ 凭据已稳定, 现在可以启动 ZCode 了'
          $script:PostSwitch = $null
          $script:VerifyTimer.Stop()
          Refresh-List; Update-Status
        }
      })
    }
    $script:VerifyTimer.Start()
    Update-Status
    return $true
  } catch {
    Write-Log "切换失败: $($_.Exception.Message)"
    return $false
  }
}

function Remove-Slot($name) {
  $dir = Join-Path $STORE $name
  if (-not (Test-Path $dir)) { Write-Log "槽位 [$name] 不存在"; return $false }
  try {
    foreach ($f in (@($FILES) + @('meta.json'))) {
      $p = Join-Path $dir $f
      if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p }
    }
    Remove-Item -LiteralPath $dir -ErrorAction Stop
    if ((Get-CurrentSlot) -eq $name) { Remove-Item -LiteralPath $MARKER -ErrorAction SilentlyContinue }
    Write-Log "已删除 [$name]"
    return $true
  } catch {
    Write-Log "删除失败: $($_.Exception.Message)"
    return $false
  }
}

# ---------------- 图形界面 ----------------
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="ZCode 多账号切换" Height="620" Width="620"
        WindowStartupLocation="CenterScreen" ResizeMode="CanMinimize"
        Background="#1e1e2e" FontFamily="Microsoft YaHei UI">
  <Grid Margin="16">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="110"/>
    </Grid.RowDefinitions>

    <DockPanel Grid.Row="0" Margin="0,0,0,10">
      <Button x:Name="RefreshBtn" DockPanel.Dock="Right" Width="64" Content="刷新" Padding="0,5"/>
      <TextBlock x:Name="StatusText" VerticalAlignment="Center" FontSize="13" Text="ZCode: 检测中…"/>
    </DockPanel>

    <ListBox x:Name="SlotList" Grid.Row="1" Background="#313244" BorderThickness="0"
             FontSize="14" Padding="6" ScrollViewer.VerticalScrollBarVisibility="Auto"/>

    <Border Grid.Row="2" Background="#181825" CornerRadius="6" Padding="10,6" Margin="0,10,0,0">
      <TextBlock x:Name="DetailText" FontSize="12" Foreground="#bac2de" TextWrapping="Wrap"
                 Text="选中账号后这里显示详情 (版本 / 用户ID / 保存时间)"/>
    </Border>

    <DockPanel Grid.Row="3" Margin="0,10,0,0">
      <Button x:Name="SaveBtn" DockPanel.Dock="Right" Width="140" Content="保存当前账号" Padding="0,5"/>
      <TextBox x:Name="NameBox" Margin="0,0,8,0" Padding="6,5" Background="#45475a" Foreground="#cdd6f4"
               BorderThickness="0" VerticalContentAlignment="Center" FontSize="13"/>
    </DockPanel>

    <UniformGrid Grid.Row="4" Columns="4" Margin="0,10,0,0">
      <Button x:Name="SwitchBtn" Content="切换" Margin="0,0,5,0" Padding="0,9"/>
      <Button x:Name="RenameBtn" Content="重命名" Margin="0,0,5,0" Padding="0,9"/>
      <Button x:Name="DelBtn" Content="删除" Margin="0,0,5,0" Padding="0,9"/>
      <Button x:Name="HelpBtn" Content="帮助" Margin="0,0,0,0" Padding="0,9"/>
    </UniformGrid>

    <TextBox x:Name="LogBox" Grid.Row="5" Margin="0,10,0,0" IsReadOnly="True" TextWrapping="Wrap"
             Background="#313244" Foreground="#a6adc8" BorderThickness="0" Padding="6"
             VerticalScrollBarVisibility="Auto" FontSize="12"/>
  </Grid>
</Window>
'@

$window = [Windows.Markup.XamlReader]::Parse($xaml)
$script:StatusText = $window.FindName('StatusText')
$script:SlotList   = $window.FindName('SlotList')
$script:NameBox    = $window.FindName('NameBox')
$script:LogBox     = $window.FindName('LogBox')
$script:DetailText = $window.FindName('DetailText')
$RefreshBtn = $window.FindName('RefreshBtn')
$SaveBtn    = $window.FindName('SaveBtn')
$SwitchBtn  = $window.FindName('SwitchBtn')
$RenameBtn  = $window.FindName('RenameBtn')
$DelBtn     = $window.FindName('DelBtn')
$HelpBtn    = $window.FindName('HelpBtn')

function Update-Status {
  $mismatch = Get-MarkerMismatchNote
  if (Test-ZcodeRunning) {
    $base = 'ZCode 正在运行 (含后台组件) — 切换前请完全退出; 仍有残留时在任务管理器结束 zcode-runtime-host'
    $color = '#f38ba8'
    $SwitchBtn.IsEnabled = $false
  } else {
    $base = 'ZCode 已退出, 可以切换账号'
    if ($mismatch) { $color = '#f9e2af' } else { $color = '#a6e3a1' }
    $SwitchBtn.IsEnabled = $true
  }
  if ($mismatch) { $script:StatusText.Text = $base + "`n⚠ " + $mismatch + ' (切换前会自动备份当前状态)' }
  else { $script:StatusText.Text = $base }
  $script:StatusText.Foreground = (Color $color)
}

function Show-Detail($name) {
  if (-not $name) {
    $script:DetailText.Text = '选中账号后这里显示详情 (版本 / 用户ID / 保存时间)'
    return
  }
  $m = Get-SlotMeta $name
  $credFile = Join-Path (Join-Path $STORE $name) 'credentials.json'
  $lines = @()
  $lines += "版本: $($m.edition)"
  if ($m.userId) { $lines += "用户ID: #$($m.userId)" }
  else {
    $fp = Get-TokenFp $credFile
    if ($fp) { $lines += "令牌指纹: #t" + ($fp.Split(':')[1]) } else { $lines += '身份: 未知' }
  }
  if ($m.savedAt) { $lines += "保存于: $($m.savedAt)" }
  $script:DetailText.Text = $lines -join "`n"
}

function Refresh-List {
  $script:SlotList.Items.Clear()
  $cur = Get-CurrentSlot
  foreach ($s in (Get-SlotNames)) {
    $m = Get-SlotMeta $s
    $shortId = Get-ShortId $m (Join-Path (Join-Path $STORE $s) 'credentials.json')

    $panel = New-Object System.Windows.Controls.StackPanel
    $panel.Orientation = 'Horizontal'
    $t0 = New-Object System.Windows.Controls.TextBlock
    if ($s -eq $cur) { $t0.Text = "● " } else { $t0.Text = '' }
    $t0.MinWidth = 22
    $t0.Foreground = (Color '#a6e3a1')
    $t1 = New-Object System.Windows.Controls.TextBlock
    $t1.Text = $s
    $t1.MinWidth = 110
    $t1.FontWeight = 'Bold'
    $t1.Foreground = (Color '#cdd6f4')
    $t1.VerticalAlignment = 'Center'
    $badge = New-Object System.Windows.Controls.Border
    $badge.Background = (Color '#313244')
    $badge.CornerRadius = '3'
    $badge.Padding = '6,1'
    $badge.Margin = '2,0,8,0'
    $badge.VerticalAlignment = 'Center'
    $bt = New-Object System.Windows.Controls.TextBlock
    $bt.Text = $m.edition
    $bt.Foreground = (EditionColor $m.edition)
    $bt.FontSize = 12
    $badge.Child = $bt
    $t2 = New-Object System.Windows.Controls.TextBlock
    $t2.Text = $shortId
    $t2.Foreground = (Color '#9399b2')
    $t2.VerticalAlignment = 'Center'
    $panel.Children.Add($t0) | Out-Null
    $panel.Children.Add($t1) | Out-Null
    $panel.Children.Add($badge) | Out-Null
    $panel.Children.Add($t2) | Out-Null

    $item = New-Object System.Windows.Controls.ListBoxItem
    $item.Content = $panel
    $item.Tag = $s
    $item.Padding = '6,8'
    if ($s -eq $cur) { $item.Background = (Color '#45475a') }
    $script:SlotList.AddChild($item)
  }
  if (-not (Get-SlotNames).Count) {
    $t = New-Object System.Windows.Controls.TextBlock
    $t.Text = '  还没有保存账号 — 在 ZCode 登录后, 直接点「保存当前账号」即可'
    $t.Foreground = (Color '#9399b2')
    $t.Margin = '8,10'
    $script:SlotList.Items.Add($t) | Out-Null
  }
  Show-Detail $null
}

$script:SlotList.Add_SelectionChanged({
  $sel = $script:SlotList.SelectedItem
  if ($sel -and $sel.Tag) { Show-Detail $sel.Tag } else { Show-Detail $null }
})
$script:SlotList.Add_MouseDoubleClick({
  $sel = $script:SlotList.SelectedItem
  if ($sel -and $sel.Tag) { if (Switch-To $sel.Tag) { Refresh-List; Update-Status } }
})
$SwitchBtn.Add_Click({
  $sel = $script:SlotList.SelectedItem
  if ($sel -and $sel.Tag) { if (Switch-To $sel.Tag) { Refresh-List; Update-Status } }
  else { Write-Log '请先在列表中选中一个账号' }
})
$RenameBtn.Add_Click({
  $sel = $script:SlotList.SelectedItem
  if (-not $sel -or -not $sel.Tag) { Write-Log '请先选中要改名的账号'; return }
  $new = [Microsoft.VisualBasic.Interaction]::InputBox("把 [$($sel.Tag)] 改名为:", '重命名账号', $sel.Tag)
  $new = $new.Trim()
  if (-not $new) { return }
  if ($new -eq $sel.Tag) { return }
  if (Rename-Slot $sel.Tag $new) { Refresh-List; Update-Status }
})
$SaveBtn.Add_Click({
  $n = $script:NameBox.Text.Trim()
  if (-not $n) {
    $n = Get-AutoName
    Write-Log "未填名字, 已自动命名为 [$n] (想改名可用「重命名」按钮)"
  }
  if (Save-Current $n) { $script:NameBox.Text = ''; Refresh-List; Update-Status }
})
$DelBtn.Add_Click({
  $sel = $script:SlotList.SelectedItem
  if (-not $sel -or -not $sel.Tag) { Write-Log '请先选中要删除的账号'; return }
  $r = [Windows.MessageBox]::Show("确定删除槽位 [$($sel.Tag)] 吗?`n(只是删除存档, 不影响当前登录)", '确认删除', 'YesNo', 'Warning')
  if ($r -eq 'Yes') { if (Remove-Slot $sel.Tag) { Refresh-List; Update-Status } }
})
$HelpBtn.Add_Click({
  [Windows.MessageBox]::Show(@'
首次录入账号:
  在 ZCode 登录某账号 → 直接点「保存当前账号」即可
  (输入框留空自动命名 账号1/账号2…; 建议用「重命名」改成好认的名字, 如 国际1)
  再登录下一个账号 → 再保存 (数量不限)

列表与详情:
  列表显示 国际版/国内版 徽标 + 用户ID前8位
  「重命名」可给账号起好认的名字 (如 国际1/国内主号)
  点选账号, 下方详情显示完整用户ID、保存时间

切换账号:
  完全退出 ZCode (含托盘图标) → 列表选中账号 → 双击或点「切换」→ 启动 ZCode

安全机制:
  每次切换前自动备份当前登录状态 (account-profiles\_autobackup-*)
  顶部黄色 ⚠ 提示 = 当前标记与实际登录身份不符 (令牌轮换不算, 按用户ID判定)
  同时只能运行一个窗口; 再次启动会自动聚焦已开的窗口

命令行版: 同目录下的 zswitch.cmd  (list / save / info 名字 / rename 旧 新 / del)
'@, '帮助') | Out-Null
})
$RefreshBtn.Add_Click({ Refresh-List; Update-Status })

$window.Add_Loaded({ Refresh-List; Update-Status })
$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(2)
$timer.Add_Tick({ Update-Status })

if ($env:ZSWITCH_GUI_NOTLAUNCH -eq '1') { Write-Output 'GUI-BUILD-OK'; exit 0 }
$timer.Start()
try {
  [void]$window.ShowDialog()
} catch {
  # 界面出错时写入日志并弹窗提示, 不再静默失败
  $log = Join-Path $PSScriptRoot 'zswitch-gui-error.log'
  "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $($_.Exception.ToString())" | Out-File $log -Encoding UTF8 -Append
  [Windows.MessageBox]::Show("界面启动出错, 详细信息已写入 $($log)`n`n$($_.Exception.Message)", 'ZCode 账号切换', 'OK', 'Error') | Out-Null
}
if ($script:SingletonMutex) { $script:SingletonMutex.Dispose() }
