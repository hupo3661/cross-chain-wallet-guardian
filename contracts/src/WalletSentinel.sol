// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { AbstractReactive } from "reactive-lib-omni/base/AbstractReactive.sol";
import { IReactive } from "reactive-lib-omni/interfaces/IReactive.sol";
import { ISystemContract } from "reactive-lib-omni/interfaces/ISystemContract.sol";

/// @title WalletSentinel — 跨链钱包守卫的 Reactive 合约（部署在 Reactive Lasna 测试网）
/// @notice 订阅源链 Vault 的三类事件并实时裁决每一笔转出申请：
///         1) WithdrawalRequested —— 核对单笔限额 / 收款白名单 / 日累计限额三项规则；
///         2) WhitelistUpdated、LimitsUpdated —— 同步镜像 Vault 的最新策略配置。
///         裁决结果通过系统合约 requestCallbackV_1_0 回调到源链的 Guardian：
///         全部合规 → approveWithdrawal 放行；任一违规 → blockWithdrawal 冻结+退款。
/// @dev 严格遵循 Omni 新模型：react() 带 onlySystem、回调只走 requestCallbackV_1_0，
///      不使用旧版 vmOnly / emit Callback 写法。react() 内只做常数级判断与记账，
///      远低于 900k gas 上限，避免重计算。
///      证据设计：每次裁决都在本合约（Lasna）发 WithdrawalApproved / ViolationDetected 事件，
///      与源链的 WithdrawalRequested、回调目标链的执行事件构成「事件→反应→回调」三段可核对哈希。
contract WalletSentinel is AbstractReactive {
    // -------------------------------------------------------------------------
    // 拦截原因码（与 Vault.blockReason / Guardian 事件保持一致）
    // -------------------------------------------------------------------------

    uint8 public constant REASON_NONE = 0;
    uint8 public constant REASON_SINGLE_LIMIT = 1;
    uint8 public constant REASON_NOT_WHITELISTED = 2;
    uint8 public constant REASON_DAILY_LIMIT = 3;

    // -------------------------------------------------------------------------
    // 订阅的事件 topic0（必须与 Vault 的事件签名逐字一致）
    // -------------------------------------------------------------------------

    uint256 internal constant TOPIC_WITHDRAWAL_REQUESTED =
        uint256(keccak256("WithdrawalRequested(uint256,address,uint256,uint256)"));
    uint256 internal constant TOPIC_WHITELIST_UPDATED = uint256(keccak256("WhitelistUpdated(address,bool)"));
    uint256 internal constant TOPIC_LIMITS_UPDATED = uint256(keccak256("LimitsUpdated(uint256,uint256)"));

    // -------------------------------------------------------------------------
    // 状态
    // -------------------------------------------------------------------------

    /// @notice 合约所有者（部署者）。只有所有者能调整接线与回调 gas 参数。
    address public immutable owner;

    /// @notice 源链 chainId（Vault 所在链，如 Base Sepolia = 84532）。回调也发回这条链。
    uint256 public immutable originChainId;

    /// @notice 被守卫的金库地址（源链）。
    address public immutable vault;

    /// @notice 回调接收方 Guardian 地址（源链）。部署接线时设置，可由所有者更新。
    address public guardian;

    /// @notice 单笔限额镜像（真值在 Vault，本镜像经 LimitsUpdated 事件同步；构造时给初始值）。
    uint256 public singleLimit;

    /// @notice 日累计限额镜像（同上）。
    uint256 public dailyLimit;

    /// @notice 白名单镜像（真值在 Vault，本镜像经 WhitelistUpdated 事件同步；构造时给初始名单）。
    mapping(address => bool) public whitelisted;

    /// @notice 按日累计的已放行金额。日序号来自 Vault 事件（源链时间），避免跨链时钟不一致。
    mapping(uint256 => uint256) public dailyApproved;

    /// @notice 放行回调的 gas 上限。
    uint64 public approveGasLimit;

    /// @notice 拦截回调的 gas 上限（含一次 ERC-20 退款转账，给得比放行更宽）。
    uint64 public blockGasLimit;

    /// @notice 已裁决的转出申请总数（展示/统计用）。
    uint256 public checksCount;

    /// @notice 已拦截的转出申请总数（展示/统计用）。
    uint256 public violationCount;

    // -------------------------------------------------------------------------
    // 事件（Lasna 侧的反应证据）
    // -------------------------------------------------------------------------

    /// @notice 一笔申请裁决为合规，已请求放行回调。originTxHash 是源链申请交易的哈希，串起三段证据。
    event WithdrawalApproved(uint256 indexed originTxHash, uint256 indexed withdrawalId, address indexed to, uint256 amount);

    /// @notice 一笔申请被拦截，已请求冻结回调。reason 为原因码（见 REASON_* 常量）。
    event ViolationDetected(uint256 indexed originTxHash, uint256 indexed withdrawalId, uint8 reason, address to, uint256 amount);

    /// @notice 白名单镜像已同步。
    event WhitelistMirrored(address indexed account, bool allowed);

    /// @notice 限额镜像已同步。
    event LimitsMirrored(uint256 singleLimit, uint256 dailyLimit);

    /// @notice Guardian 接线地址变更。
    event GuardianUpdated(address indexed guardian);

    /// @notice 回调 gas 参数变更。
    event CallbackGasLimitsUpdated(uint64 approveGasLimit, uint64 blockGasLimit);

    // -------------------------------------------------------------------------
    // 错误
    // -------------------------------------------------------------------------

    error NotOwner(address sender);
    error ZeroAddress();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner(msg.sender);
        _;
    }

    /// @param originChainId_ 源链 chainId。
    /// @param vault_ 源链金库地址。
    /// @param guardian_ 源链 Guardian 地址（可先传 address(0)，部署后用 setGuardian 接线）。
    /// @param singleLimit_ 初始单笔限额镜像（应与 Vault 初始值一致）。
    /// @param dailyLimit_ 初始日累计限额镜像（应与 Vault 初始值一致）。
    /// @param initialWhitelist_ 初始白名单镜像（应与 Vault 初始名单一致；之后的变更走事件同步）。
    constructor(
        uint256 originChainId_,
        address vault_,
        // guardian_ may legitimately be address(0) at construction: deployment order is
        // Vault -> Sentinel -> Guardian, and the address is wired afterwards via setGuardian()
        // (which does enforce a non-zero check).
        // forge-lint: disable-next-line(missing-zero-check)
        address guardian_,
        uint256 singleLimit_,
        uint256 dailyLimit_,
        address[] memory initialWhitelist_
    ) payable {
        if (vault_ == address(0)) revert ZeroAddress();
        owner = msg.sender;
        originChainId = originChainId_;
        vault = vault_;
        guardian = guardian_;
        singleLimit = singleLimit_;
        dailyLimit = dailyLimit_;
        approveGasLimit = 500_000;
        blockGasLimit = 1_000_000;
        for (uint256 i = 0; i < initialWhitelist_.length; i++) {
            whitelisted[initialWhitelist_[i]] = true;
        }

        SYSTEM.subscribe(originChainId_, vault_, TOPIC_WITHDRAWAL_REQUESTED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(originChainId_, vault_, TOPIC_WHITELIST_UPDATED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(originChainId_, vault_, TOPIC_LIMITS_UPDATED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    // -------------------------------------------------------------------------
    // 接线与参数（仅所有者）
    // -------------------------------------------------------------------------

    /// @notice 设置/更新 Guardian 地址（部署顺序 Vault → Sentinel → Guardian 时最后回填）。
    function setGuardian(address guardian_) external onlyOwner {
        if (guardian_ == address(0)) revert ZeroAddress();
        guardian = guardian_;
        emit GuardianUpdated(guardian_);
    }

    /// @notice 调整两类回调的 gas 上限（目标链 gas 环境变化时用）。
    function setCallbackGasLimits(uint64 approveGasLimit_, uint64 blockGasLimit_) external onlyOwner {
        approveGasLimit = approveGasLimit_;
        blockGasLimit = blockGasLimit_;
        emit CallbackGasLimitsUpdated(approveGasLimit_, blockGasLimit_);
    }

    // -------------------------------------------------------------------------
    // 反应入口（仅系统合约可调用）
    // -------------------------------------------------------------------------

    /// @notice 系统合约在订阅事件上链后调用。非本金库/非源链的记录直接忽略（订阅之外的防御性过滤）。
    function react(IReactive.LogRecord calldata log_) external onlySystem {
        if (log_.chainId != originChainId || log_.contractAddress != vault) {
            return;
        }
        if (log_.topic0 == TOPIC_WITHDRAWAL_REQUESTED) {
            _checkWithdrawal(log_);
        } else if (log_.topic0 == TOPIC_WHITELIST_UPDATED) {
            // casting to 'uint160' is safe because topic1 is the ABI encoding of an address (low 160 bits)
            // forge-lint: disable-next-line(unsafe-typecast)
            address account = address(uint160(log_.topic1));
            bool allowed = abi.decode(log_.data, (bool));
            whitelisted[account] = allowed;
            emit WhitelistMirrored(account, allowed);
        } else if (log_.topic0 == TOPIC_LIMITS_UPDATED) {
            (uint256 newSingle, uint256 newDaily) = abi.decode(log_.data, (uint256, uint256));
            singleLimit = newSingle;
            dailyLimit = newDaily;
            emit LimitsMirrored(newSingle, newDaily);
        }
    }

    // -------------------------------------------------------------------------
    // 裁决逻辑
    // -------------------------------------------------------------------------

    /// @notice 核对一笔转出申请并发出相应回调。
    /// @dev 检查顺序固定为：单笔限额 → 白名单 → 日累计限额，首个命中的违规即为拦截原因。
    ///      日累计只统计已放行的金额：被拦申请不占用额度（额度语义是「当天最多能转出多少」）。
    function _checkWithdrawal(IReactive.LogRecord calldata log_) internal {
        uint256 withdrawalId = log_.topic1;
        // casting to 'uint160' is safe because topic2 is the ABI encoding of an address (low 160 bits)
        // forge-lint: disable-next-line(unsafe-typecast)
        address to = address(uint160(log_.topic2));
        (uint256 amount, uint256 day) = abi.decode(log_.data, (uint256, uint256));

        checksCount += 1;

        uint8 reason = REASON_NONE;
        if (amount > singleLimit) {
            reason = REASON_SINGLE_LIMIT;
        } else if (!whitelisted[to]) {
            reason = REASON_NOT_WHITELISTED;
        } else if (dailyApproved[day] + amount > dailyLimit) {
            reason = REASON_DAILY_LIMIT;
        }

        if (reason == REASON_NONE) {
            dailyApproved[day] += amount;
            emit WithdrawalApproved(log_.txHash, withdrawalId, to, amount);
            _requestCallback(
                abi.encodeWithSignature("approveWithdrawal(address,uint256)", address(0), withdrawalId),
                approveGasLimit
            );
        } else {
            violationCount += 1;
            emit ViolationDetected(log_.txHash, withdrawalId, reason, to, amount);
            _requestCallback(
                abi.encodeWithSignature("blockWithdrawal(address,uint256,uint8)", address(0), withdrawalId, reason),
                blockGasLimit
            );
        }
    }

    /// @notice 通过系统合约请求一次 V1.0 回调。payload 第一个参数固定留 address(0) 占位，
    ///         回调代理送达时会把它替换为本合约地址，供 Guardian 用 onlyCallbackSender 鉴权。
    function _requestCallback(bytes memory payload_, uint64 gasLimit_) internal {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: originChainId,
                recipient: guardian,
                gasLimit: gasLimit_,
                payload: payload_
            })
        );
    }
}
