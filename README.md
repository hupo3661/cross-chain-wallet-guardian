# Wallet Sentinel — 跨链钱包守卫

Reactive Omni Buildathon · 赛道 2「Set It and Forget It」参赛作品。

用户在 Base Sepolia 的金库合约 `Vault` 设定单笔转出上限、收款白名单、每日累计上限；
部署在 Reactive Lasna 测试网的 Reactive 合约订阅金库的转出申请事件，在 `react()` 中核对规则，
异常时回调 Base Sepolia 的 `Guardian` 合约冻结金库并把资金退回安全地址，合规则放行。

## 目录

- `contracts/` — Foundry 工程（src 合约、script 部署脚本、test 测试）
- `frontend/` — 极简演示页（静态页 + ethers.js，列出闭环三段哈希）
- `docs/` — 架构与复现说明

## 提交物清单（DoraHacks 提交时填）

- [ ] 本仓库公开链接：
- [ ] 已部署合约地址：Vault（Base Sepolia）/ Reactive（Lasna）/ Guardian（Base Sepolia）：
- [ ] 闭环交易哈希（申请 → 反应 → 回调，正常与异常各一组）：
- [ ] 演示视频（< 3 分钟）链接：

## 钱包地址（仅地址，无密钥）

- 部署者：0x207514c258857a24509b0f808e959E4846A516ed（测试网专用）
