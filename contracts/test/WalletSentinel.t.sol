// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { Vault } from "../src/Vault.sol";
import { Guardian } from "../src/Guardian.sol";
import { WalletSentinel } from "../src/WalletSentinel.sol";
import { IReactive } from "reactive-lib-omni/interfaces/IReactive.sol";
import { MockToken } from "./mocks/MockToken.sol";
import { SentinelMockSystem } from "./mocks/SentinelMockSystem.sol";

/// @title WalletSentinel 端到端测试
/// @notice 在单机 Foundry 环境里仿真完整闭环：Vault 发事件 → 测试把事件日志转成 LogRecord
///         喂给 WalletSentinel.react() → MockSystem 立即按回调约定送达 Guardian → Vault 执行/拦截。
///         本地只有一个 EVM 上下文，「源链」与「Lasna」靠合约角色区分，chainId 用 sentinel 配置值回填。
contract WalletSentinelTest is Test {
    address internal constant SYSTEM_ADDR = 0x8888888888888888888888888888888888888888;

    bytes32 internal constant WITHDRAWAL_REQUESTED_TOPIC = keccak256("WithdrawalRequested(uint256,address,uint256,uint256)");
    bytes32 internal constant WHITELIST_UPDATED_TOPIC = keccak256("WhitelistUpdated(address,bool)");
    bytes32 internal constant LIMITS_UPDATED_TOPIC = keccak256("LimitsUpdated(uint256,uint256)");

    uint256 internal constant SINGLE_LIMIT = 100;
    uint256 internal constant DAILY_LIMIT = 250;
    uint256 internal constant DEPOSIT = 1_000;

    SentinelMockSystem internal sys;
    MockToken internal token;
    Vault internal vault;
    Guardian internal guardian;
    WalletSentinel internal sentinel;

    address internal owner;
    address internal safe;
    address internal bob; // 白名单收款人
    address internal carol; // 非白名单收款人

    function setUp() public {
        vm.warp(1_700_000_000);
        owner = makeAddr("owner");
        safe = makeAddr("safe");
        bob = makeAddr("bob");
        carol = makeAddr("carol");

        SentinelMockSystem impl = new SentinelMockSystem();
        vm.etch(SYSTEM_ADDR, address(impl).code);
        sys = SentinelMockSystem(SYSTEM_ADDR);

        token = new MockToken();

        vm.startPrank(owner);
        vault = new Vault(address(token), safe, SINGLE_LIMIT, DAILY_LIMIT);
        vault.setWhitelisted(bob, true);

        address[] memory initialWhitelist = new address[](1);
        initialWhitelist[0] = bob;
        sentinel = new WalletSentinel(block.chainid, address(vault), address(0), SINGLE_LIMIT, DAILY_LIMIT, initialWhitelist);
        guardian = new Guardian(SYSTEM_ADDR, address(sentinel), vault);
        vault.setGuardian(address(guardian));
        sentinel.setGuardian(address(guardian));
        vm.stopPrank();

        token.mint(owner, 10_000);
        vm.startPrank(owner);
        token.approve(address(vault), 10_000);
        vault.deposit(DEPOSIT);
        vm.stopPrank();
    }

    // -------------------------------------------------------------------------
    // 仿真辅助：把真实事件日志转成 LogRecord 喂给 react()
    // -------------------------------------------------------------------------

    function _today() internal view returns (uint256) {
        return block.timestamp / 1 days;
    }

    function _toLog(VmSafe.Log memory rec) internal view returns (IReactive.LogRecord memory log_) {
        log_.chainId = sentinel.originChainId();
        log_.contractAddress = rec.emitter;
        log_.topic0 = rec.topics.length > 0 ? uint256(rec.topics[0]) : 0;
        log_.topic1 = rec.topics.length > 1 ? uint256(rec.topics[1]) : 0;
        log_.topic2 = rec.topics.length > 2 ? uint256(rec.topics[2]) : 0;
        log_.topic3 = rec.topics.length > 3 ? uint256(rec.topics[3]) : 0;
        log_.data = rec.data;
        log_.blockNumber = block.number;
        log_.txHash = uint256(keccak256(abi.encodePacked(rec.topics, rec.data, block.number)));
    }

    /// @notice 在已 recordLogs 的前提下，找到 Vault 发出的指定事件并以系统合约身份喂给 react()。
    function _feedRecorded(bytes32 topic0) internal {
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        int256 found = -1;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(vault) && logs[i].topics.length > 0 && logs[i].topics[0] == topic0) {
                found = int256(i);
            }
        }
        require(found >= 0, "event not found");
        IReactive.LogRecord memory log_ = _toLog(logs[uint256(found)]);
        vm.prank(SYSTEM_ADDR);
        sentinel.react(log_);
    }

    /// @notice 发起一笔转出申请并立即把事件喂给 Sentinel（触发回调自动送达）。
    function _requestAndReact(address to, uint256 amount) internal returns (uint256 id) {
        vm.recordLogs();
        vm.prank(owner);
        id = vault.requestWithdrawal(to, amount);
        _feedRecorded(WITHDRAWAL_REQUESTED_TOPIC);
    }

    function _status(uint256 id) internal view returns (Vault.WithdrawalStatus status, uint8 reason) {
        (, , , status, reason) = vault.withdrawals(id);
    }

    // -------------------------------------------------------------------------
    // 关键路径
    // -------------------------------------------------------------------------

    function test_compliant_withdrawal_approved_end_to_end() public {
        uint256 id = _requestAndReact(bob, 50);
        assertEq(id, 1);

        (Vault.WithdrawalStatus status, uint8 reason) = _status(id);
        assertEq(uint8(status), uint8(Vault.WithdrawalStatus.Executed));
        assertEq(reason, 0);
        assertEq(token.balanceOf(bob), 50);
        assertEq(token.balanceOf(address(vault)), DEPOSIT - 50);
        assertEq(vault.reserved(), 0);
        assertEq(vault.dailyExecuted(_today()), 50);

        assertEq(sentinel.checksCount(), 1);
        assertEq(sentinel.violationCount(), 0);
        assertEq(sentinel.dailyApproved(_today()), 50);

        // 回调请求的参数证据：由 Sentinel 发起、送 Guardian、目标链正确。
        assertEq(sys.callbackCount(), 1);
        assertEq(sys.lastCallbackRequester(), address(sentinel));
        assertEq(sys.lastCallbackRecipient(), address(guardian));
        assertEq(sys.lastCallbackChainId(), sentinel.originChainId());
    }

    function test_over_single_limit_blocked_frozen_and_refunded() public {
        uint256 id = _requestAndReact(bob, SINGLE_LIMIT + 50);

        (Vault.WithdrawalStatus status, uint8 reason) = _status(id);
        assertEq(uint8(status), uint8(Vault.WithdrawalStatus.Rejected));
        assertEq(reason, sentinel.REASON_SINGLE_LIMIT());
        assertTrue(vault.frozen());
        assertEq(token.balanceOf(safe), SINGLE_LIMIT + 50);
        assertEq(token.balanceOf(bob), 0);
        assertEq(vault.reserved(), 0);
        assertEq(sentinel.violationCount(), 1);
        assertEq(sentinel.dailyApproved(_today()), 0);
    }

    function test_non_whitelisted_blocked() public {
        uint256 id = _requestAndReact(carol, 50);

        (Vault.WithdrawalStatus status, uint8 reason) = _status(id);
        assertEq(uint8(status), uint8(Vault.WithdrawalStatus.Rejected));
        assertEq(reason, sentinel.REASON_NOT_WHITELISTED());
        assertTrue(vault.frozen());
        assertEq(token.balanceOf(safe), 50);
        assertEq(token.balanceOf(carol), 0);
    }

    function test_daily_limit_blocked_on_third_withdrawal() public {
        _requestAndReact(bob, 100);
        _requestAndReact(bob, 100);
        assertEq(sentinel.dailyApproved(_today()), 200);
        assertEq(token.balanceOf(bob), 200);

        uint256 id3 = _requestAndReact(bob, 100); // 200 + 100 > 250 日限额
        (Vault.WithdrawalStatus status, uint8 reason) = _status(id3);
        assertEq(uint8(status), uint8(Vault.WithdrawalStatus.Rejected));
        assertEq(reason, sentinel.REASON_DAILY_LIMIT());
        assertTrue(vault.frozen());
        assertEq(token.balanceOf(safe), 100);
        assertEq(sentinel.dailyApproved(_today()), 200); // 被拦不占额度
    }

    function test_unfreeze_and_resume_after_block() public {
        _requestAndReact(carol, 10); // 非白名单 → 拦截冻结
        assertTrue(vault.frozen());

        vm.prank(owner);
        vault.unfreeze();
        assertFalse(vault.frozen());

        uint256 id = _requestAndReact(bob, 40);
        (Vault.WithdrawalStatus status, ) = _status(id);
        assertEq(uint8(status), uint8(Vault.WithdrawalStatus.Executed));
        assertEq(token.balanceOf(bob), 40);
    }

    // -------------------------------------------------------------------------
    // 配置镜像同步
    // -------------------------------------------------------------------------

    function test_limits_update_via_event_changes_enforcement() public {
        vm.recordLogs();
        vm.prank(owner);
        vault.setLimits(200, 500);
        _feedRecorded(LIMITS_UPDATED_TOPIC);
        assertEq(sentinel.singleLimit(), 200);
        assertEq(sentinel.dailyLimit(), 500);

        uint256 id = _requestAndReact(bob, 150); // 旧限额会拦、新限额放行
        (Vault.WithdrawalStatus status, ) = _status(id);
        assertEq(uint8(status), uint8(Vault.WithdrawalStatus.Executed));
        assertEq(token.balanceOf(bob), 150);
    }

    function test_whitelist_removal_via_event_blocks() public {
        vm.recordLogs();
        vm.prank(owner);
        vault.setWhitelisted(bob, false);
        _feedRecorded(WHITELIST_UPDATED_TOPIC);
        assertFalse(sentinel.whitelisted(bob));

        uint256 id = _requestAndReact(bob, 50);
        (Vault.WithdrawalStatus status, uint8 reason) = _status(id);
        assertEq(uint8(status), uint8(Vault.WithdrawalStatus.Rejected));
        assertEq(reason, sentinel.REASON_NOT_WHITELISTED());
    }

    // -------------------------------------------------------------------------
    // 防御性行为
    // -------------------------------------------------------------------------

    function test_react_reverts_for_non_system() public {
        IReactive.LogRecord memory log_;
        log_.chainId = sentinel.originChainId();
        log_.contractAddress = address(vault);
        log_.topic0 = uint256(WITHDRAWAL_REQUESTED_TOPIC);
        log_.topic1 = 1;
        log_.topic2 = uint256(uint160(bob));
        log_.data = abi.encode(50, _today());

        vm.expectRevert();
        sentinel.react(log_);
    }

    function test_react_ignores_foreign_contract_and_chain() public {
        IReactive.LogRecord memory log_;
        log_.chainId = sentinel.originChainId();
        log_.contractAddress = makeAddr("otherVault");
        log_.topic0 = uint256(WITHDRAWAL_REQUESTED_TOPIC);
        log_.topic1 = 1;
        log_.topic2 = uint256(uint160(bob));
        log_.data = abi.encode(50, _today());

        vm.prank(SYSTEM_ADDR);
        sentinel.react(log_);
        assertEq(sentinel.checksCount(), 0);
        assertEq(sys.callbackCount(), 0);

        // 链不对也忽略
        log_.contractAddress = address(vault);
        log_.chainId = sentinel.originChainId() + 999;
        vm.prank(SYSTEM_ADDR);
        sentinel.react(log_);
        assertEq(sentinel.checksCount(), 0);
        assertEq(sys.callbackCount(), 0);
    }

    function test_callback_request_recorded_when_delivery_disabled() public {
        sys.setDeliverDisabled(true);

        uint256 id = _requestAndReact(bob, 50);

        assertEq(sys.callbackCount(), 1);
        assertEq(sys.lastCallbackRecipient(), address(guardian));
        assertEq(sys.lastCallbackChainId(), sentinel.originChainId());
        bytes memory payload = sys.lastCallbackPayload();
        bytes4 selector;
        assembly {
            selector := mload(add(payload, 32))
        }
        assertEq(selector, Guardian.approveWithdrawal.selector);

        // 未送达 → 申请仍在 Pending，资金未动
        (Vault.WithdrawalStatus status, ) = _status(id);
        assertEq(uint8(status), uint8(Vault.WithdrawalStatus.Pending));
        assertEq(token.balanceOf(bob), 0);
    }
}
