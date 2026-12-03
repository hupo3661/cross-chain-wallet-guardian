# Wallet Sentinel 部署与演示 RUNBOOK（测试网）

> 用途：测试币到账后照此执行，完成「部署 → 接线 → 演示闭环 → 收集三段哈希证据」。
> 所有命令在 `~/workspace/reactive/wallet-sentinel/contracts/` 下运行；Foundry 在 `~/.foundry/bin`。
> 私钥只经环境变量 `PRIVATE_KEY` 注入（从 `~/workspace/evm-wallet/evm-wallet.json` 本机读取），绝不写进任何文件、不进聊天。

## 0. 前置核对（缺一不可）

- [ ] 钱包 0x207514c258857a24509b0f808e959E4846A516ed 余额：
  - Lasna lREACT ≥ 1（Sentinel 预充 0.5 + gas）
  - Base Sepolia ETH ≥ 0.05（部署 Vault/Guardian + 演示交易 gas）
  - 查余额：`cast balance --rpc-url lasna <钱包>`、`cast balance --rpc-url base_sepolia <钱包>`
- [ ] **CALLBACK_PROXY 已从 Reactive 官方文档核实**（docs.reactive.network 的 Callback Proxy 地址表，Base Sepolia 行）。
      未核实前禁止部署 Guardian——地址猜错回调永远到不了。计划文件里只核实过 Base Sepolia 水龙头
      合约 `0x2afaFD298b23b62760711756088F75B7409f5967`（那是领 Base Sepolia ETH 换 lREACT 用的，不是回调代理，别混）。
- [ ] 演示参数定版：DEMO_MODE=1（自部署 MockToken）；SINGLE_LIMIT=1000 ether、DAILY_LIMIT=2500 ether；
      WHITELIST = 一个演示收款地址（与部署者不同，便于演示「不在白名单被拦」时换地址对比）。

## 1. 部署（五步，顺序不可乱）

```bash
export PATH="$HOME/.foundry/bin:$PATH"
cd ~/workspace/reactive/wallet-sentinel/contracts
export PRIVATE_KEY=<本机读取，不回显>
# 限额走环境变量时必须给 wei 原始数值（vm.envOr 按十进制整数解析，不认 ether 后缀）：
export DEMO_MODE=1 SINGLE_LIMIT=1000000000000000000000 DAILY_LIMIT=2500000000000000000000
#   ↑ 即单笔 1000 枚、日累计 2500 枚（MockToken 18 位精度）
export WHITELIST=<演示收款地址>

# 1) 源链：Vault（+演示资产 MockToken）
forge script script/DeployAll.s.sol:DeployVault --rpc-url base_sepolia --broadcast
#    记下 VAULT_ADDRESS 与 ASSET 地址 → export VAULT_ADDRESS=...

# 2) Lasna：WalletSentinel（预充 0.5 lREACT，部署即订阅 Vault 事件）
forge script script/DeployAll.s.sol:DeploySentinel --rpc-url lasna --broadcast
#    记下 SENTINEL_ADDRESS → export SENTINEL_ADDRESS=...

# 3) 源链：Guardian（CALLBACK_PROXY 填第 0 步核实到的官方地址）
export CALLBACK_PROXY=<官方核实地址>
forge script script/DeployAll.s.sol:DeployGuardian --rpc-url base_sepolia --broadcast
#    记下 GUARDIAN_ADDRESS → export GUARDIAN_ADDRESS=...

# 4) 源链接线：Vault.setGuardian
forge script script/DeployAll.s.sol:WireAll --rpc-url base_sepolia --broadcast

# 5) Lasna 接线：WalletSentinel.setGuardian
forge script script/DeployAll.s.sol:WireSentinel --rpc-url lasna --broadcast
```

## 2. 接线后断言核对（演示前必过，任一不过先修再演）

- [ ] `cast call --rpc-url lasna $SENTINEL_ADDRESS "debt(address)(uint256)" $SENTINEL_ADDRESS` → 必须为 0（欠费静默停摆红线）。
- [ ] Sentinel 镜像与 Vault 真值一致：
  `cast call --rpc-url lasna $SENTINEL_ADDRESS "singleLimit()(uint256)"` == Vault 的 `singleLimit()`；
  `dailyLimit()` 同理；`whitelisted(<演示收款地址>)` 两边都为 true。
  （初始名单靠构造参数对齐；若不一致，用 Vault.setLimits/setWhitelisted 重新发事件同步，或改 Sentinel 构造参数重部署。）
- [ ] `cast call --rpc-url base_sepolia $VAULT_ADDRESS "guardian()(address)"` == GUARDIAN_ADDRESS；
      Sentinel 的 `guardian()` == GUARDIAN_ADDRESS。

## 3. 资金准备

- [ ] 所有者备币并存款（MockToken.mint 无权限限制）：先
      `cast send --rpc-url base_sepolia $ASSET "mint(address,uint256)" <部署者地址> 10000000000000000000000`（mint 10000 枚），
      再 `cast send --rpc-url base_sepolia $ASSET "approve(address,uint256)" $VAULT_ADDRESS 10000000000000000000000`，
      最后调 Vault `deposit(uint256)` 存入 10000 枚（参数同为 wei 值 10000000000000000000000）。

## 4. 演示闭环（三段证据各取哈希，逐段记录到 docs/evidence-<日期>.md）

| 场景 | 操作（源链，Vault.requestWithdrawal） | 预期 |
|---|---|---|
| A 合规放行 | to=白名单地址，amount=500 | Sentinel 发 WithdrawalApproved → 回调 → Vault.WithdrawalExecuted，收款方到账 500 |
| B 超单笔限额 | to=白名单地址，amount=1500（>1000） | ViolationDetected(reason=1) → 回调 → Vault 冻结 + 金额退回安全地址（WithdrawalBlocked/VaultFrozen） |
| C 解冻恢复 | 所有者 Vault.unfreeze() 后重复场景 A 小额 | 恢复放行 |
| D 非白名单（可选） | to=陌生地址，amount=100 | ViolationDetected(reason=2) → 冻结+退款 |

每场景记录三段哈希：① 源链申请交易哈希（WithdrawalRequested 所在 tx）；
② Lasna 反应交易哈希（WithdrawalApproved / ViolationDetected 所在 tx，可在 Lasna 浏览器按 Sentinel 地址查）；
③ 回调执行交易哈希（Guardian/Vault 执行事件所在 tx）。三段齐全才算闭环证据（比赛生死线）。

注意：场景 B/D 后金库被冻结，后续场景前先 unfreeze；日累计按 UTC 日对齐，演示跨日注意额度重置。

## 5. 提交物清单（对照比赛要求逐项打勾）

- [ ] 公开 GitHub 仓库（代码 + README + 本 RUNBOOK + design.md）——仓库创建待账号侧完成
- [ ] 已部署合约地址：Vault / WalletSentinel / Guardian（+ 资产地址）
- [ ] 闭环交易哈希：至少场景 A、B 两组三段哈希
- [ ] ≤3 分钟演示视频（录屏脚本思路同 Kiroween 工具链：无头录制演示页 + 浏览器哈希核对画面）
- [ ] 演示页 frontend/ 填入真实地址与哈希（当前为占位）

## 已知未决

- CALLBACK_PROXY（Base Sepolia）官方地址：`0x476F44b11F5C942c58f4c8E3d0300E5710743585`（2026-12-03 已从 dev.reactive.network/origins-and-destinations 核实并用于部署，见 `~/workspace/reactive/进度-2026-12-03.md`）。
- Sentinel 初始资金 0.5 lREACT 是否够多次演示：每次反应/回调都计费，演示前查 debt，余额低先补充再演。
