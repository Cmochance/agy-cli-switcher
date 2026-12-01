# agy-cli-switcher

<p align="center">
  <a href="README.md">简体中文</a> |
  <a href="README.en.md">English</a> |
  <a href="documents/CHANGELOG.md">Changelog</a>
</p>

<p align="center">
  <a href="https://github.com/Cmochance/agy-cli-switcher/stargazers"><img alt="GitHub stars" src="https://img.shields.io/github/stars/Cmochance/agy-cli-switcher?style=social"></a>
  <a href="LICENSE.txt"><img alt="License" src="https://img.shields.io/github/license/Cmochance/agy-cli-switcher"></a>
  <a href="https://www.swift.org/"><img alt="Swift" src="https://img.shields.io/badge/Swift-5.10-F05138?logo=swift&logoColor=white"></a>
  <a href="https://developer.apple.com/macos/"><img alt="macOS" src="https://img.shields.io/badge/macOS-13%2B-000000?logo=apple&logoColor=white"></a>
</p>

**agy-cli-switcher** 在 macOS 上切换 Antigravity CLI（`agy`）和 Google Colab CLI（`colab`）的登录。有两种形式：终端里的命令 `agy-cs`，和菜单栏工具 Agy Switcher。两者是同一个程序，用同一份数据，可以只装一种，也可以都装。

当前版本 **v0.2.5**（详见 [Changelog](documents/CHANGELOG.md)）。

## 能做什么

- 在多个 `agy` 或 `colab`（加 `colab` 前缀，如 `agy-cs colab ls`）登录之间切换，并记下名字、邮箱和当前项
- Agy Switcher 在菜单栏里列出已保存的账号和额度，点一项完成切换，底栏按钮可在 Antigravity 和 Colab 之间切换
- `agy-cs ls` 显示 Antigravity 账号的套餐，以及 Gemini 5 小时和 7 天额度的剩余量与重置时间；`agy-cs colab ls` 显示 Colab 账号的剩余 CU 算力、消耗速率和活跃会话数
- `agy-cs switch` 在终端里选择：第 1 项是当前账号，不能选；第 2 项新增账号；之后是已保存账号。完成后在当前终端启动 `agy`（Colab 不额外重启进程）
- `agy-cs switch add` 直接新增账号，不进入选择。Antigravity 先保住当前登录，再在终端里打开 `agy`。Colab 打开浏览器登录，允许后自动完成，不打开终端
- `agy-cs switch <名字>` 只切换，不启动 `agy`
- 当前账号以钥匙串里实际的登录为准。还开着的 `agy` 把自己的登录写回钥匙串时，显示会跟着变
- 钥匙串里的登录还没保存过时自动保存，名字用邮箱 `@` 前面的字符；这个名字被别的账号占着就加 `-2`
- 换到另一个邮箱时删除 `~/.gemini/antigravity-cli/.quota_cache.json`。`~/.gemini/antigravity-cli/conversations` 保持不动
- 界面语言默认跟随系统，可选 `zh-Hans`、`zh-Hant`、`en`、`ja`

## 安装

需要 macOS 13 或更新的系统，Apple 芯片和 Intel 都可以。下面两种形式任选。

### 菜单栏工具 Agy Switcher

1. 在 [Releases](https://github.com/Cmochance/agy-cli-switcher/releases/latest) 下载 `Agy-Switcher-v0.2.5-macOS-universal.dmg`，打开后把 `Agy Switcher.app` 拖到旁边的“应用程序”上
2. 第一次打开时系统会拦住它，因为它没有经过 Apple 公证。到“系统设置 → 隐私与安全性”里点“仍要打开”

也可以在终端里下载。这样下载的文件不带 `com.apple.quarantine` 标记，不用去系统设置里放行：

```bash
tmp="$(mktemp -d)" && \
  curl -fL -o "$tmp/Agy-Switcher.dmg" https://github.com/Cmochance/agy-cli-switcher/releases/download/v0.2.5/Agy-Switcher-v0.2.5-macOS-universal.dmg && \
  hdiutil attach -quiet -nobrowse -readonly -mountpoint "$tmp/mnt" "$tmp/Agy-Switcher.dmg" && \
  { ditto "$tmp/mnt/Agy Switcher.app" "/Applications/Agy Switcher.app"; copied=$?; hdiutil detach -quiet "$tmp/mnt"; [ "$copied" -eq 0 ]; } && \
  open "/Applications/Agy Switcher.app"
```

`mktemp -d` 建的目录只有你自己能进，前一步没成功后面就不执行。拷贝不管成没成功，磁盘映像都会卸载。

更新时先退出 Agy Switcher 并删掉旧的 `Agy Switcher.app`，再装新的。

### 命令 `agy-cs`

预编译的是单个文件：

```bash
mkdir -p ~/.local/bin
curl -fL https://github.com/Cmochance/agy-cli-switcher/releases/download/v0.2.5/agy-cs-v0.2.5-macOS-universal.tar.gz | tar -xz -C ~/.local/bin
```

已经装了 Agy Switcher 的话不用再下载，包里就是同一个程序：

```bash
mkdir -p ~/.local/bin
ln -s "/Applications/Agy Switcher.app/Contents/MacOS/agy-cs" ~/.local/bin/agy-cs
```

也可以从源码编译，需要 Xcode 或 Command Line Tools 里的 Swift：

```bash
git clone https://github.com/Cmochance/agy-cli-switcher.git
cd agy-cli-switcher
make install
```

`make install` 会编译 release，并把 `~/.local/bin/agy-cs` 指到仓库里的 `build/agy-cs`。

终端要能找到 `~/.local/bin`：

```bash
export PATH="$HOME/.local/bin:$PATH"
```

每个下载的文件在同一页上都有一个同名加 `.sha256` 的文件。两个放在一起就可以核对，比如 `shasum -a 256 -c Agy-Switcher-v0.2.5-macOS-universal.dmg.sha256`。

## 快速开始

1. 执行 `agy-cs` 查看已保存的账号
2. 执行 `agy-cs switch` 选择账号，或登录一个新账号
3. 执行 `agy-cs help` 查看全部指令

## 菜单栏工具

点菜单栏上的图标打开面板。

- 每行是一个已保存的账号：Antigravity 显示邮箱、套餐和 5h、7d 额度；Colab 显示邮箱、CU 余额、消耗速率和活跃会话数。打勾的是当前账号；同一个登录存了几个名字时，这几行都打勾，并在邮箱后面带上名字
- 底栏“新增账号…”右侧的按钮在 **Antigravity** 和 **Colab** 之间切换当前面板显示，选择会记在 `~/.agy-cs/provider`
- 点一行就切换过去，和 `agy-cs switch <名字>`（或 `agy-cs colab switch <名字>`）一样，只切换，不启动 `agy`
- 按住一行上下拖可以调整顺序，和 `agy-cs move <名字> <位置>` 一样
- 保存当前登录时，名字下面已经存着别的账号的话，会先问要不要替换
- “刷新额度”和 `agy-cs refresh quota` 一样。打开面板时额度记录超过 1 分钟没更新，会自动在后台查一次，按钮上的箭头转圈表示正在查
- “新增账号…”：Antigravity 打开终端执行 `agy-cs switch add`。Colab 在浏览器里登录，允许后自动完成；浏览器改成显示授权码时，在面板里粘贴。登录完再点开面板就能看到新账号
- Antigravity 模式下顶栏提供 **账号 / 会话 / 统计** 三个页签：`会话` 展示当前或选定本地会话的上下文窗口拆解、压缩状态、生成速度、`5` 分钟缓存观察倒计时与子智能体汇总；`统计` 展示本轮周限额周期或其他时间范围内的请求/Token/API 参考费用折线、53 周热力图和模型健康时间线（关闭面板后自动回到 `账号` 页）
- 每行右边的 `…` 里可以改名、删除。齿轮里可以保存当前登录、切换 Antigravity 禁止旧会话回写登录开关、切换菜单栏显示上下文与速度（在图标旁实时显示占用率与 `tok/s`）、切换“切换账号时一并切换 Ghostty 里的 agy 会话”、换语言、退出
- 右键点菜单栏图标也可以退出
- 打开面板读记下来的结果和钥匙串里当前登录的邮箱。记录超过 1 分钟没更新时，另起后台进程查一次（和 `agy-cs refresh quota` 一样），1 分钟内不重复查；面板关着时不联网

## 命令

| 命令 | 作用 |
|---|---|
| `agy-cs` | 列出已保存的账号 |
| `current` | 显示钥匙串里当前登录的邮箱 |
| `list` | 列出已保存的账号，以及最近一次记下的套餐和额度。`ls` 相同 |
| `save <名字>` | 把当前登录存成一个名字。名字下面已经存着另一个登录时不替换 |
| `save <名字> --force` | 名字下面已经存着另一个登录时，替换它 |
| `switch` | 在终端里选择。第 1 项是当前账号，不能选；第 2 项新增账号；之后是已保存账号。完成后在当前终端启动 `agy` |
| `switch add` | 直接新增账号，不进入选择。先保住当前登录，再打开 `agy` |
| `switch <名字>` | 切换到已保存的账号，不启动 `agy` |
| `next` | 切换到下一个已保存的账号 |
| `refresh quota` | 重新查询所有已保存账号的套餐和额度，然后列出来 |
| `rename <新名字>` | 把当前账号改名 |
| `rename <旧名字> <新名字>` | 把指定账号改名 |
| `move <名字> <位置>` | 把账号移到列表的第几位，1 是最前面。`ls`、`switch` 的选择、`next` 和菜单栏面板都按这个顺序 |
| `rm <名字>` | 删除一个已保存的副本，不改当前登录 |
| `guard` | 查看是否禁止旧 Antigravity 会话回写登录 |
| `guard on` / `off` | 开启或关闭禁止旧会话回写登录。开启后切号会监控旧 `agy` 进程，发现回写旧账号时自动恢复当前账号 |
| `stats` | 查看本机 Antigravity（合并桌面端与 CLI）用量概览、热力图和模型健康时间线 |
| `session` | 查看当前或指定 Antigravity 会话的上下文窗口拆解、缓存命中和生成速度 |
| `statusbar [on\|off]` | 开启或关闭菜单栏实时显示上下文与速度 |
| `relaunch [on\|off]` | 开启或关闭切换账号时一并切换 Ghostty 里的 agy 会话，见下一节 |
| `language` | 显示或切换界面语言。`lg` 相同 |
| `help` | 显示全部指令 |

## 切换账号时一并切换 agy 会话

默认关闭。`agy-cs relaunch on`（或面板齿轮里的开关）开启后，切换到另一个邮箱时，会列出还开着的 `agy` 会话，逐个让你选“切换”或“不切换”，默认不切换：

- 面板：每个会话一行，后面是“不重启 | 重启”，底部一个“确认”。全部保持默认就只切换账号。确认之前关掉面板，什么都不改
- 终端：`switch <名字>`、`next`、不带名字的 `switch`、`switch add` 逐个问 `[y/N]`，直接回车就是不切换。没有终端时全部不切换
- 选了“切换”的会话会被结束（只发一次 `SIGTERM`），然后在原来的 Ghostty 面板里用新账号重新打开：有对话的执行 `agy --conversation=<id>` 接着原对话，还没发过消息的按原来的参数重新打开
- 正在执行任务的会话会标出来，重启会中断它。选完之后才开始执行任务的会话不会被中断
- 只支持 Ghostty 1.4.0 及以上。其他终端、tmux 里的会话，以及拿不准的会话会跳过，并说明原因，例如“「xxx」会话已跳过：不在 Ghostty 里”
- 面板第一次控制 Ghostty 时，系统会问要不要允许 Agy Switcher 控制 Ghostty。在 Ghostty 里执行命令行时不会问
- 输入框里还没发出去的文字不会保留

## 套餐和额度

```
* alice  alice@example.com  Pro   5h 62% 11-21 23:35  7d 100%
  bob    bob@example.com    Free  7d 99% 11-28 18:23
```

- 每一项是剩余的百分比，后面是重置时间（本机时区）。剩余 100% 时不显示重置时间
- 过了重置时间的项按 100% 显示
- 账号没有的额度不显示，也不留空位。免费账号通常只显示 7 日额度
- `Pro（非付费）` 表示套餐是 Pro，但 Google 没有把它算作付费订阅，用不了付费订阅才开放的 Gemini 4 模型（Carbon、Neon 等）
- `ls` 只读记下来的结果，不联网
- 当前账号正在用 `agy` 时，额度跟着 `agy` 自己在本机记下的数字走（用着的时候大约每分钟更新一次），不用等下一次查询。只在能确认是同一个账号时才用它
- `agy-cs refresh quota` 立刻把所有账号查一遍并列出来
- `switch`、`next` 和新增账号成功之后，会另起一个后台进程去查。切换不等它，也不受它影响；通常几秒后 `ls` 就是新的。后台那次有账号没查到时，下一次 `ls` 会提示
- 查询用的是 `agy` 自己使用的接口。Google 没有公开这些接口，`agy` 升级后可能失效

## 数据放在哪

| 位置 | 内容 |
|---|---|
| `~/.agy-cs/` | Antigravity 的名字、邮箱、顺序、语言、provider 选择、`block-writeback`/`guard.json`、`status-telemetry`、`relaunch-sessions`、`account-timeline.json`、脱敏遥测缓存与 90 天历史归档，以及套餐和额度记录。不含登录密钥。“新增账号…”用的 `add-account.command` 也在这里 |
| `~/.agy-cs/colab/` | Colab 的非密钥账号记录、排序、CU 额度缓存和锁 |
| `~/.gemini/antigravity-cli/accounts/` | `agy` 自己的登录副本 |
| `~/.gemini/antigravity-cli/cache/quota_snapshot.json` | `agy` 自己记下的当前登录的额度。只读，用来显示当前账号的额度，不改也不删 |
| `~/.config/colab-cli/accounts/` | Colab 账号副本与按账号隔离的 `sessions.json` / `sessions.attached.json` 备份（`history/` 和 `colab.log` 保持不动） |
| 钥匙串里的 generic password | Antigravity 为 service `gemini` / account `antigravity`；Colab 为 service `google-colab-cli` / account `oauth_token`。切换时只替换对应条目 |

目录权限是 `700`，文件权限是 `600`。

## 界面文字

四种语言的句子在 [`Sources/AgyAccount/i18n`](Sources/AgyAccount/i18n)。直接改对应的 txt，说明在该目录的 `README.md`。改完执行 `make install`。

## 本地开发

```bash
make test       # swift test --disable-sandbox
make install    # 重新编译并更新 ~/.local/bin/agy-cs
make app        # 生成 build/Agy Switcher.app，用 open "build/Agy Switcher.app" 打开
make dist       # 生成 dist/ 里的两个发布包和各自的 .sha256
```

`make test` 执行 `swift test --disable-sandbox`。

推一个 `v` 开头的 tag 会触发发布流程：跑测试、执行 `make dist`，然后建一个 draft release。tag 要和 `Packaging/Info.plist` 里的版本号一致。

## 许可证

MIT License。完整文本见 [LICENSE.txt](LICENSE.txt)。
