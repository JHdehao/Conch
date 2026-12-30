# Security Policy / 安全政策

## Supported Versions

| Version | Supported |
| ------- | --------- |
| `0.2.x` | ✅ Yes |
| `< 0.2.0` | ❌ No |

## Reporting a Vulnerability

Conch handles sensitive infrastructure including SSH/Mosh credentials, Apple Keychain storage, local/remote coding-agent execution approvals, and an embedded userspace Tailscale node. **Please do NOT report security vulnerabilities through public GitHub issues.**

Instead, please use **[GitHub Security Advisories](https://github.com/JHdehao/Conch/security/advisories/new)** to report the issue privately.

Please include:
- Affected component (`Conch/` iOS/macOS app or `desktop/` Rust/Rune app) and version/commit
- Steps to reproduce or a minimal proof of concept
- Potential impact (e.g. credential exposure, approval bypass, command injection)

We aim to acknowledge reports within **72 hours** and share a remediation timeline after triage.

## Security Architecture Notes

- **No third-party relay**: SSH, Mosh, VNC, and control-plane RPC stay directly between your devices and hosts (or your own Tailscale tailnet).
- **Least-privilege approvals**: Destructive agent actions and shell commands are gated by explicit approval cards (`control_response` / `control_cancel_request`) and `CommandRisk` checks.
- **No hardcoded secrets**: Official releases ship unsigned IPAs and binaries built strictly by public GitHub Actions workflows. Verify downloads with `SHA256SUMS.txt` published alongside each Release.

---

### 中文说明

请勿在公开 Issue 中提交安全漏洞，请通过 **[GitHub Security Advisories](https://github.com/JHdehao/Conch/security/advisories/new)** 私密提交。我们通常会在 **72 小时内**确认并跟进修复。每个 Release 均附带 `SHA256SUMS.txt` 供校验下载产物。
