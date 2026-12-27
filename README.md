# Cloud PC Setup

项目仓库 · [Gitee（码云）](https://gitee.com/WuKaiXiong8/cloud-pc-setup) · [GitCode（AtomGit）](https://atomgit.com/Wukaixiong8/cloud-pc-setup) · [GitHub](https://github.com/gugugaga008/cloud-pc-setup)

在新 Windows 云桌面中安装 Tailscale、Cua Driver 与 Windows OpenSSH Server，让主力机通过私网调用已登录桌面的 Cua Driver。支持 Windows 10/11 x64 和具备图形桌面的 Windows Server。Tailscale 从官方下载，Cua Driver 默认使用 [Gitee 安装依赖包](https://gitee.com/WuKaiXiong8/cloud-pc-setup/releases/download/cua-v0.86.0-win64/cua-0.86.0-win64.zip)，解压前校验 SHA256。加 `-CuaSource GitHub` 可改用官方 GitHub 发布源。指定 `-AssetSource` 的优先级最高。

## 部署

在主力机运行 `tailscale ip -4`，取同一台主力机的 Ed25519 公钥第二列（`id_ed25519.pub` 中的 Base64 字段）。仅使用你自己的主力机信息。该公钥会获得目标云电脑上指定管理员账户的 SSH 登录权限。

已完成 Tailscale 登录但 Cua 下载失败时，结束之前的重试并重新运行下方命令，脚本会自动保留设备名。也可从 [AtomGit 脚本页](https://atomgit.com/Wukaixiong8/cloud-pc-setup/blob/main/install.ps1) 获取脚本。

在云电脑图形桌面中，用本地管理员账户打开 64 位 Windows PowerShell（以管理员身份运行）。用户名支持英文、数字、点、下划线和连字符。将下面两个占位符换成自己的值。

```powershell
& ([scriptblock]::Create((irm https://gitee.com/WuKaiXiong8/cloud-pc-setup/raw/main/install.ps1))) '<主力机 Tailscale IPv4>' '<主力机 Ed25519 公钥第二列>'
```

需要登录时，终端会询问 Tailscale machine name。输入设备名（例如 win-01），或直接回车沿用已有名称或系统默认值。支持 1 至 63 个英文字母、数字和中划线，首尾为字母或数字，自动转换为小写。已登录时自动保留设备名。需要改名或预设名称时，在命令末尾加 `-TailscaleName win-01`。Windows 计算机名保持原值。

首次连接时，把黄色登录链接复制到主力机浏览器，加入同一个 tailnet。终端等待 15 分钟，登录成功后自动继续。已连接时跳过登录。主力机应在云电脑的 Tailscale 对等设备中可见。若需要设备审批，请在控制台完成。最终 JSON 中的 `tailscale_name` 优先显示当前 MagicDNS 的设备名。重名或控制台手动覆盖时，实际名称可能与输入不同。

## 使用本地安装包或其他镜像

将本仓库的 `install.ps1` 和单独的 assets 文件夹放在一起，在这个目录用管理员 PowerShell 执行。也可以把最后一个参数换成包含下列文件的 HTTPS 目录地址。

```powershell
& ([scriptblock]::Create((Get-Content .\install.ps1 -Raw))) '<主力机 Tailscale IPv4>' '<主力机 Ed25519 公钥第二列>' -AssetSource .\assets
```

assets 目录需要以下原始文件，保持原名和文件字节。脚本逐一核对哈希，使用临时副本将 Cua 下载步骤改为读取本地文件，并保留安装器的签名检查。

- [Tailscale 1.106.6 x64 MSI](https://pkgs.tailscale.com/stable/tailscale-setup-1.106.6-amd64.msi)
- Cua 官方安装器 [install.ps1](https://raw.githubusercontent.com/trycua/cua/cua-driver-rs-v0.86.0/libs/cua-driver/scripts/install.ps1) 和 [_install-common.psm1](https://raw.githubusercontent.com/trycua/cua/cua-driver-rs-v0.86.0/libs/cua-driver/scripts/_install-common.psm1)
- [Cua 0.86.0 发行文件](https://github.com/trycua/cua/releases/tag/cua-driver-rs-v0.86.0) 中的 `cua-driver-rs-0.86.0-windows-x86_64-cli.zip`、同名的 `.zip.sigstore.json` 与 `SHA256SUMS`

本地安装仍需要云电脑连通 Tailscale 控制服务。缺少 OpenSSH Server 时，Windows 还需要能获取可选功能。个人连接参数保存在部署方手里，公开镜像只同步通用文件。

## 行为与恢复

中途失败后直接重跑同一条命令。脚本每次读取当前状态，已完成的步骤显示 `[SKIP]`。即使安装已完成，仍会核对主力机是否可见、驱动签名、桌面读取与 SSH 配置。未完成的下载需要重新下载。

| 组件 | 重跑时的行为 |
| --- | --- |
| Tailscale | 复用安装、在线会话和名称，仅在服务停止时启动它。 |
| Cua Driver | 复用已有程序和运行中的任务，缺少任务时注册，停止时启动。已禁用的任务会提示人工检查。 |
| SSH | 复用主机密钥、匹配的文件权限和运行中的服务。只在防火墙规则缺失或不匹配时创建或原位更新专用规则。 |

- 新安装使用 Tailscale 1.106.6、Cua Driver 0.86.0。安装器检查签名和 Cua 安装脚本哈希，配置 Cua 登录任务，读取应用列表验证桌面可见。已安装时优先复用。
- 针对全新 SSH 环境。保留已有自定义 sshd_config 并停止，避免接管现有登录。新配置只接受指定来源与公钥，关闭密码认证。禁用默认 OpenSSH 入站规则，创建仅允许主力机 Tailscale IPv4 连接本机私网地址 TCP 22 的规则。请保留云厂商控制台或 RDP 作为独立管理入口。
- 脚本不会自动重启。中断后可使用相同参数重跑。主力机更换 IP 或密钥时，需要管理员在云端核对并更新专用 SSH 配置、密钥与防火墙。要立即撤销访问，在云端执行 `Stop-Service sshd` 和 `Set-Service sshd -StartupType Disabled`，再移除专用规则和公钥。

## 主力机验证

核对 SSH 首次连接显示的 Ed25519 指纹与云端输出一致。将 USER 和 IP 换成输出的用户名和云端 Tailscale 地址。

```sh
ssh -T USER@IP cua-driver status
ssh -T USER@IP cua-driver call list_apps
```

MCP 客户端本地命令示例。Windows 的 SSH 会话必须通过命名管道连接桌面进程。使用同一账户，并保持云电脑用户登录。断开远程桌面后应再验证一次，云厂商的锁屏或自动注销策略会影响操作。

```json
{
  "mcpServers": {
    "cua-win01": {
      "command": "ssh",
      "args": [
        "-T",
        "-o",
        "BatchMode=yes",
        "USER@IP",
        "cua-driver.exe",
        "mcp",
        "--socket",
        "\\\\.\\pipe\\cua-driver"
      ]
    }
  }
}
```

[官方远程桌面接入说明](https://cua.ai/docs/cua-driver/guides/vms-and-remote#windows-over-ssh)
