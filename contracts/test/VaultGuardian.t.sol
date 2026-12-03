// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { Vault } from "../src/Vault.sol";
import { Guardian } from "../src/Guardian.sol";
import { AbstractCallback } from "reactive-lib-omni/base/AbstractCallback.sol";
import { AbstractPayer } from "reactive-lib-omni/base/AbstractPayer.sol";
import { MockToken } from "./mocks/MockToken.sol";

/// @title Vault + Guardian 单元测试（不经 Sentinel，直接验证目标链侧的权限与资金规则）。
contract VaultGuardianTest is Test {
    address internal constant PROXY = address(0xCA11BAC); // 回调代理替身地址（本地无真实代理，仅作构造参数）

    MockToken internal token;
    Vault internal vault;
    Guardian internal guardian;

    address internal owner;
    address internal safe;
    address internal bob;
    address internal sentinelAddr; // Guardian 认可的回调发送方（仿真中即 WalletSentinel 地址）

    function setUp() public {
        vm.warp(1_700_000_000);
        owner = makeAddr("owner");
        safe = makeAddr("safe");
        bob = makeAddr("bob");
        sentinelAddr = makeAddr("sentinel");

        token = new MockToken();
        vm.startPrank(owner);
        vault = new Vault(address(token), safe, 100, 250);
        guardian = new Guardian(PROXY, sentinelAddr, vault);
        vault.setGuardian(address(guardian));
        vm.stopPrank();

        token.mint(owner, 10_000);
        vm.startPrank(owner);
        token.approve(address(vault), 10_000);
        vault.deposit(1_000);
        vm.stopPrank();
    }

    function _request(address to, uint256 amount) internal returns (uint256 id) {
        vm.prank(owner);
        id = vault.requestWithdrawal(to, amount);
    }

    // -------------------------------------------------------------------------
    // Vault 权限与不变量
    // -------------------------------------------------------------------------

    function test_execute_withdrawal_only_guardian() public {
        uint256 id = _request(bob, 50);
        vm.expectRevert(abi.encodeWithSelector(Vault.NotGuardian.selector, address(this)));
        vault.executeWithdrawal(id);
    }

    function test_freeze_and_refund_only_guardian() public {
        uint256 id = _request(bob, 50);
        vm.expectRevert(abi.encodeWithSelector(Vault.NotGuardian.selector, address(this)));
        vault.freezeAndRefund(id, 1);
    }

    function test_request_reverts_when_frozen() public {
        uint256 id = _request(bob, 50);
        vm.prank(PROXY);
        guardian.blockWithdrawal(sentinelAddr, id, 1);
        assertTrue(vault.frozen());

        vm.prank(owner);
        vm.expectRevert(Vault.VaultIsFrozen.selector);
        vault.requestWithdrawal(bob, 10);
    }

    function test_unfreeze_only_owner() public {
        uint256 id = _request(bob, 50);
        vm.prank(PROXY);
        guardian.blockWithdrawal(sentinelAddr, id, 1);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(Vault.NotOwner.selector, bob));
        vault.unfreeze();
    }

    function test_reserved_prevents_overcommit() public {
        _request(bob, 800);
        assertEq(vault.reserved(), 800);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Vault.InsufficientBalance.selector, 200, 300));
        vault.requestWithdrawal(bob, 300);
    }

    function test_double_execution_reverts() public {
        uint256 id = _request(bob, 50);
        vm.prank(PROXY);
        guardian.approveWithdrawal(sentinelAddr, id);
        vm.expectRevert(abi.encodeWithSelector(Vault.WithdrawalNotPending.selector, id));
        vm.prank(PROXY);
        guardian.approveWithdrawal(sentinelAddr, id);
    }

    // -------------------------------------------------------------------------
    // Guardian 回调鉴权与转发
    // -------------------------------------------------------------------------

    function test_guardian_approve_executes_withdrawal() public {
        uint256 id = _request(bob, 50);
        vm.prank(PROXY);
        guardian.approveWithdrawal(sentinelAddr, id);

        (, , , Vault.WithdrawalStatus status, ) = vault.withdrawals(id);
        assertEq(uint8(status), uint8(Vault.WithdrawalStatus.Executed));
        assertEq(token.balanceOf(bob), 50);
        assertEq(vault.reserved(), 0);
    }

    function test_guardian_block_freezes_and_refunds() public {
        uint256 id = _request(bob, 70);
        vm.prank(PROXY);
        guardian.blockWithdrawal(sentinelAddr, id, 2);

        (, , , Vault.WithdrawalStatus status, uint8 reason) = vault.withdrawals(id);
        assertEq(uint8(status), uint8(Vault.WithdrawalStatus.Rejected));
        assertEq(reason, 2);
        assertTrue(vault.frozen());
        assertEq(token.balanceOf(safe), 70);
        assertEq(token.balanceOf(bob), 0);
    }

    function test_guardian_rejects_wrong_callback_sender() public {
        uint256 id = _request(bob, 50);
        address impostor = makeAddr("impostor");
        vm.expectRevert(
            abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, impostor, sentinelAddr)
        );
        vm.prank(PROXY);
        guardian.approveWithdrawal(impostor, id);

        vm.expectRevert(
            abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, impostor, sentinelAddr)
        );
        vm.prank(PROXY);
        guardian.blockWithdrawal(impostor, id, 1);
    }

    function test_guardian_rejects_non_proxy_caller() public {
        // 即使偽造正確的 sentinelAddr，非回調代理直接調用也必須被拒。
        uint256 id = _request(bob, 50);
        vm.expectRevert(
            abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), PROXY)
        );
        guardian.approveWithdrawal(sentinelAddr, id);
    }
}
