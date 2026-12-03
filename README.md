# zswitch — ZCode 多账号免登录切换

Windows 下在多个 ZCode 账号之间免登录切换的桌面工具:保存当前登录的账号到"槽位",之后双击即可秒切,无需重新走 OAuth 登录流程。

提供两个入口:

- **图形界面**(`zswitch-gui.cmd`):账号列表 / 版本徽标 / 一键切换 / 重命名 / 删除,双击即用
- **命令行**(`zswitch.cmd`):适合脚本与远程场景

## 功能

- **免登录切换**:把 `credentials.json` / `provider_config.json` 快照到槽位,切换时还原,全程不弹登录
- **国内 / 国际版识别**:按凭据里的 OAuth 提供方(bigmodel / zai)自动判定并打徽标
- **账号身份展示**:已验证的用户ID 或令牌指纹(SHA256 前 16 位,不显示任何密钥内容)
- **重复保存防护**:同一账号(令牌指纹相同)拒绝重复保存
- **令牌续期感知**:切换时若检测到令牌是同一账号自动续期,会把最新状态回写槽位
- **切换前自动备份**:每次切换前把当前登录状态存入 `_autobackup-时间戳/`,任何情况都不丢数据
- **后台残留检测**:ZCode 未完全退出(含 `zcode-runtime-host` 后台组件)时拒绝切换并提示
- **设备注册跟随切换**:同步处理 `setting.json` 里的 `webRemoteControlRelayV2Device`,按账号身份存档 / 写回,避免切换后被"拉回"原账号
- **切换后稳定性复核**:后台定时确认凭据没有被其他进程改写,异常时明确警告
- **单实例保护**:重复启动 GUI 不会开新窗口,而是聚焦已开的窗口

## 环境要求

- Windows 10/11
- GUI 版:Windows 自带 PowerShell 5.1(WPF),无需安装任何依赖
- 命令行版:[Node.js](https://nodejs.org)(任意较新版本)

## 安装

把整个文件夹放到任意位置(例如 `D:\zswitch`),无需安装:

```
zswitch-gui.cmd   双击启动图形界面
zswitch-gui.vbs   无控制台闪窗的静默启动(可选)
zswitch.cmd       命令行入口
zswitch.js        命令行实现
zswitch-gui.ps1   图形界面实现
```

## 使用

### 录入账号(每个账号只需一次)

1. 启动 ZCode,登录账号 A
2. 完全退出 ZCode(托盘图标也要退出)
3. 双击 `zswitch-gui.cmd`,点「保存当前账号」(名字留空自动编号,建议改成好认的名字如 `国际1`)
4. 启动 ZCode,登录账号 B,重复上述步骤

### 切换账号

1. 完全退出 ZCode(含托盘;若任务管理器里仍有 `zcode-runtime-host`,结束它)
2. 打开切换工具,选中账号,双击或点「切换」
3. 看到「✓ 凭据已稳定」后启动 ZCode,即以新账号身份登录

### 命令行

```text
zswitch list          列出所有账号(国内/国际版 + 身份短ID,* 为当前)
zswitch save [名字]   保存/更新当前登录账号(不填名字自动编号)
zswitch <名字>        切换到该账号(等价 zswitch use <名字>)
zswitch info <名字>   查看账号详情
zswitch rename 旧 新  重命名
zswitch del <名字>    删除槽位(只删槽位内的已知文件)
zswitch help          帮助
```

## 工作原理

ZCode 把登录凭据明文存放在 `%USERPROFILE%\.zcode\v2\credentials.json`。zswitch 在**完全退出 ZCode 后**把这几个文件快照到 `%USERPROFILE%\.zcode\account-profiles\<槽位名>\`,切换时再还原回去,从而实现免登录的多账号切换。

槽位结构:

```
~/.zcode/account-profiles/
├── _current.txt          当前标记
├── _autobackup-*/        每次切换前的自动备份
└── <槽位名>/
    ├── credentials.json  账号凭据快照
    ├── provider_config.json
    ├── meta.json         版本/用户ID/保存时间
    └── setting-device.json  该账号的中继设备注册(如有)
```

## 安全须知

⚠️ **凭据以明文形式保存在本地磁盘**(这与 ZCode 本身的行为一致,本工具不改变它)。请:

- 不要把 `~/.zcode/account-profiles/` 分享或提交到任何仓库
- 在共用电脑上谨慎使用
- 本工具不会上传任何数据,全部逻辑都在本地完成

## 常见问题

**切换后又被改回原账号?**
有 ZCode 后台组件(`zcode-runtime-host` 等)未退出,启动时把内存里的旧凭据写回。请完全退出 ZCode 并结束后台组件再切换;工具的「后台残留检测」和「切换后复核」会帮你拦截并提示。

**为什么切换前必须完全退出 ZCode?**
ZCode 退出时会用内存中的账号状态覆盖凭据文件,若不退出,切换结果会被覆盖。

**列表里的 `#t...` 是什么?**
令牌指纹(哈希前 16 位),用于区分账号,不是用户ID,也不泄露任何密钥内容。`#` 后不带 `t` 的是已验证的用户ID 前 8 位。

**槽位保存错了 / 想重来?**
直接删除槽位即可,只影响存档,不影响当前登录。每次切换前的自动备份也在 `_autobackup-*` 里,可随时手动找回。

## License

MIT
