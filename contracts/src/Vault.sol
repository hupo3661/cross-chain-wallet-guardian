// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IERC20 } from "forge-std/interfaces/IERC20.sol";

/// @title Vault — Wallet Sentinel 的金库合约（部署在源链 / 回调目标链，如 Base Sepolia）
/// @notice 持有一个 ERC-20 资产。所有转出先走「申请 → 守卫核对 → 回调执行/拦截」流程：
///         本合约只强制结构性不变量（未冻结、余额充足、仅 Guardian 可执行），
///         策略核对（单笔限额 / 白名单 / 日累计限额）全部由 Lasna 上的 WalletSentinel 在 react() 中完成，
///         核对结果通过 Reactive 回调送达 Guardian，再由 Guardian 调用本合约执行或冻结退款。
/// @dev 事件设计即证据设计：WithdrawalRequested 的 topics/data 携带 Sentinel 核对所需的全部字段，
///      执行/拦截/冻结/解冻均有独立事件，供演示页与评委按哈希逐段核对闭环。
contract Vault {
    /// @notice 转出申请的生命周期状态。
    enum WithdrawalStatus {
        Pending,
        Executed,
        Rejected
    }

    /// @notice 一笔转出申请。资金在裁决前始终留在金库内（仅做额度预留），因此拦截时可直接退回安全地址。
    struct Withdrawal {
        address to;
        uint256 amount;
        uint256 day; // 申请时刻的 UTC 日序号（block.timestamp / 1 days），日累计限额按此对齐
        WithdrawalStatus status;
        uint8 blockReason; // 被拦截时的原因码（与 WalletSentinel 的原因码一致），未拦截为 0
    }

    // -------------------------------------------------------------------------
    // 状态
    // -------------------------------------------------------------------------

    /// @notice 金库所有者（用户本人）。只有所有者能存款、发起转出申请、改配置、解冻。
    address public immutable owner;

    /// @notice 金库持有的 ERC-20 资产。
    IERC20 public immutable asset;

    /// @notice 拦截时资金退回的安全地址（用户预设，如冷钱包）。
    address public safeAddress;

    /// @notice 唯一有权执行/拦截转出的 Guardian 合约地址（部署后由所有者接线设置）。
    address public guardian;

    /// @notice 冻结开关。被冻结后禁止新的转出申请；已裁决的资金流不受影响。
    bool public frozen;

    /// @notice 单笔转出上限（策略真值存本合约，Sentinel 通过 LimitsUpdated 事件镜像）。
    uint256 public singleLimit;

    /// @notice 每日累计转出上限（同上）。
    uint256 public dailyLimit;

    /// @notice 收款白名单（策略真值存本合约，Sentinel 通过 WhitelistUpdated 事件镜像）。
    mapping(address => bool) public whitelist;

    /// @notice 全部转出申请，键为申请 id（从 1 开始自增）。
    mapping(uint256 => Withdrawal) public withdrawals;

    /// @notice 下一个申请 id。
    uint256 public nextWithdrawalId;

    /// @notice 已预留给 Pending 申请的总额。可用余额 = 资产余额 - reserved，防止多笔申请超额占用。
    uint256 public reserved;

    /// @notice 按日统计的已执行转出额（仅记账/展示用；限额裁决以 Sentinel 的镜像账为准）。
    mapping(uint256 => uint256) public dailyExecuted;

    /// @notice 防重入锁（1=未锁，2=已锁）。资产是外部 ERC-20，转账回调可能重入，资金函数一律加锁。
    uint256 private _reentrancyStatus = 1;

    // -------------------------------------------------------------------------
    // 事件（topics/data 布局是 Sentinel 订阅与解析的契约，不要随意改签名）
    // -------------------------------------------------------------------------

    /// @notice 转出申请已创建。topic1 = id，topic2 = to，data = abi.encode(amount, day)。
    event WithdrawalRequested(uint256 indexed id, address indexed to, uint256 amount, uint256 day);

    /// @notice 申请已放行执行，资金已转给收款人。
    event WithdrawalExecuted(uint256 indexed id, address indexed to, uint256 amount);

    /// @notice 申请被拦截：金库已冻结，被拦金额已退回安全地址。
    event WithdrawalBlocked(uint256 indexed id, uint8 reason, uint256 amount, address safeAddress);

    /// @notice 金库被冻结（由拦截触发）。
    event VaultFrozen(uint256 indexed id, uint8 reason);

    /// @notice 所有者手动解冻，金库恢复接受转出申请。
    event VaultUnfrozen(address indexed by);

    /// @notice 白名单变更。Sentinel 订阅此事件同步镜像。topic1 = account，data = abi.encode(allowed)。
    event WhitelistUpdated(address indexed account, bool allowed);

    /// @notice 限额变更。Sentinel 订阅此事件同步镜像。data = abi.encode(singleLimit, dailyLimit)。
    event LimitsUpdated(uint256 singleLimit, uint256 dailyLimit);

    /// @notice 安全地址变更。
    event SafeAddressUpdated(address indexed safeAddress);

    /// @notice Guardian 接线完成。
    event GuardianUpdated(address indexed guardian);

    /// @notice 所有者存入资产。
    event Deposited(address indexed from, uint256 amount);

    // -------------------------------------------------------------------------
    // 错误
    // -------------------------------------------------------------------------

    error NotOwner(address sender);
    error NotGuardian(address sender);
    error VaultIsFrozen();
    error VaultNotFrozen();
    error ZeroAddress();
    error ZeroAmount();
    error InsufficientBalance(uint256 available, uint256 required);
    error WithdrawalNotPending(uint256 id);
    error TransferFailed();
    error ReentrantCall();

    modifier nonReentrant() {
        if (_reentrancyStatus == 2) revert ReentrantCall();
        _reentrancyStatus = 2;
        _;
        _reentrancyStatus = 1;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner(msg.sender);
        _;
    }

    modifier onlyGuardian() {
        if (msg.sender != guardian) revert NotGuardian(msg.sender);
        _;
    }

    /// @param asset_ 金库持有的 ERC-20。
    /// @param safeAddress_ 拦截退款的安全地址。
    /// @param singleLimit_ 单笔转出上限（0 表示未设限前不允许部署误用，部署方应传入真实值）。
    /// @param dailyLimit_ 每日累计转出上限。
    constructor(address asset_, address safeAddress_, uint256 singleLimit_, uint256 dailyLimit_) {
        if (asset_ == address(0) || safeAddress_ == address(0)) revert ZeroAddress();
        owner = msg.sender;
        asset = IERC20(asset_);
        safeAddress = safeAddress_;
        singleLimit = singleLimit_;
        dailyLimit = dailyLimit_;
    }

    // -------------------------------------------------------------------------
    // 配置（仅所有者）。每次变更都发事件，Sentinel 据此保持镜像一致。
    // -------------------------------------------------------------------------

    /// @notice 接线：设置 Guardian 地址（部署顺序为 Vault → Sentinel → Guardian，最后回填）。
    function setGuardian(address guardian_) external onlyOwner {
        if (guardian_ == address(0)) revert ZeroAddress();
        guardian = guardian_;
        emit GuardianUpdated(guardian_);
    }

    /// @notice 设置收款白名单。
    function setWhitelisted(address account_, bool allowed_) external onlyOwner {
        if (account_ == address(0)) revert ZeroAddress();
        whitelist[account_] = allowed_;
        emit WhitelistUpdated(account_, allowed_);
    }

    /// @notice 设置单笔/日累计限额。
    function setLimits(uint256 singleLimit_, uint256 dailyLimit_) external onlyOwner {
        singleLimit = singleLimit_;
        dailyLimit = dailyLimit_;
        emit LimitsUpdated(singleLimit_, dailyLimit_);
    }

    /// @notice 设置安全地址。
    function setSafeAddress(address safeAddress_) external onlyOwner {
        if (safeAddress_ == address(0)) revert ZeroAddress();
        safeAddress = safeAddress_;
        emit SafeAddressUpdated(safeAddress_);
    }

    // -------------------------------------------------------------------------
    // 资金流
    // -------------------------------------------------------------------------

    /// @notice 所有者存入资产（需先 approve）。
    function deposit(uint256 amount_) external nonReentrant onlyOwner {
        if (amount_ == 0) revert ZeroAmount();
        emit Deposited(msg.sender, amount_);
        _transferFrom(msg.sender, address(this), amount_);
    }

    /// @notice 发起一笔转出申请。资金不立即转出，只预留额度并发事件等待 Sentinel 裁决。
    /// @dev 故意不在此处做限额/白名单核对：策略裁决是 Sentinel 的职责（比赛要展示反应层在做真活）。
    ///      本合约只保证：未冻结、收款非零地址、金额为正、可用余额充足。
    /// @return id 申请 id。
    function requestWithdrawal(address to_, uint256 amount_) external nonReentrant onlyOwner returns (uint256 id) {
        if (frozen) revert VaultIsFrozen();
        if (to_ == address(0)) revert ZeroAddress();
        if (amount_ == 0) revert ZeroAmount();
        uint256 available = asset.balanceOf(address(this)) - reserved;
        if (available < amount_) revert InsufficientBalance(available, amount_);

        id = ++nextWithdrawalId;
        uint256 day = block.timestamp / 1 days;
        withdrawals[id] = Withdrawal({
            to: to_,
            amount: amount_,
            day: day,
            status: WithdrawalStatus.Pending,
            blockReason: 0
        });
        reserved += amount_;
        emit WithdrawalRequested(id, to_, amount_, day);
    }

    /// @notice 放行执行（仅 Guardian 在收到 Sentinel 的放行回调后调用）。
    function executeWithdrawal(uint256 id_) external nonReentrant onlyGuardian {
        Withdrawal storage w = withdrawals[id_];
        if (w.status != WithdrawalStatus.Pending) revert WithdrawalNotPending(id_);
        w.status = WithdrawalStatus.Executed;
        reserved -= w.amount;
        dailyExecuted[w.day] += w.amount;
        emit WithdrawalExecuted(id_, w.to, w.amount);
        _transfer(w.to, w.amount);
    }

    /// @notice 拦截处置（仅 Guardian 在收到 Sentinel 的拦截回调后调用）：
    ///         标记申请被拒、冻结金库、把被拦金额从金库退回安全地址。
    /// @param reason_ Sentinel 给出的拦截原因码（1=超单笔限额，2=不在白名单，3=超日累计限额）。
    function freezeAndRefund(uint256 id_, uint8 reason_) external nonReentrant onlyGuardian {
        Withdrawal storage w = withdrawals[id_];
        if (w.status != WithdrawalStatus.Pending) revert WithdrawalNotPending(id_);
        w.status = WithdrawalStatus.Rejected;
        w.blockReason = reason_;
        reserved -= w.amount;
        frozen = true;
        emit WithdrawalBlocked(id_, reason_, w.amount, safeAddress);
        emit VaultFrozen(id_, reason_);
        _transfer(safeAddress, w.amount);
    }

    /// @notice 所有者解冻。解冻是人工动作：先线下核对拦截原因，再恢复金库。
    function unfreeze() external onlyOwner {
        if (!frozen) revert VaultNotFrozen();
        frozen = false;
        emit VaultUnfrozen(msg.sender);
    }

    // -------------------------------------------------------------------------
    // 内部转账（检查返回值，兼容不返回 bool 的老式代币时按失败处理）
    // -------------------------------------------------------------------------

    function _transfer(address to_, uint256 amount_) internal {
        // every call path into _transfer/_transferFrom is nonReentrant-guarded at the external entry point
        // forge-lint: disable-next-line(reentrancy-no-eth)
        if (!asset.transfer(to_, amount_)) revert TransferFailed();
    }

    function _transferFrom(address from_, address to_, uint256 amount_) internal {
        // see _transfer: all external entry points are nonReentrant-guarded
        // forge-lint: disable-next-line(reentrancy-no-eth)
        if (!asset.transferFrom(from_, to_, amount_)) revert TransferFailed();
    }
}
