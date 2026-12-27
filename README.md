# Cloud PC Setup

在新 Windows 云桌面中安装 Tailscale、Cua Driver 与 Windows OpenSSH Server，让主力机通过私网调用已登录桌面的 Cua Driver。支持 Windows 10/11 x64 和具备图形桌面的 Windows Server。需要可以访问 Windows 可选功能、GitHub 和 Tailscale 的网络。

## 部署

在主力机运行 `tailscale ip -4`，取同一台主力机的 Ed25519 公钥第二列（`id_ed25519.pub` 中的 Base64 字段）。仅使用你自己的主力机信息。该公钥会获得目标云电脑上指定管理员账户的 SSH 登录权限。

在云电脑图形桌面中，用本地管理员账户打开 64 位 Windows PowerShell（以管理员身份运行）。用户名支持英文、数字、点、下划线和连字符。将下面两个占位符换成自己的值。

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/gugugaga008/cloud-pc-setup/main/install.ps1))) '<主力机 Tailscale IPv4>' '<主力机 Ed25519 公钥第二列>'
```

首次连接时，把黄色登录链接复制到主力机浏览器，加入同一个 tailnet。终端等待 15 分钟，登录成功后自动继续。已连接时跳过登录。主力机应在云电脑的 Tailscale 对等设备中可见。若需要设备审批，请在控制台完成。终端会输出当前云电脑的信息和 SSH 主机指纹。

## 行为与恢复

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
