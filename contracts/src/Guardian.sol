// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { AbstractCallback } from "reactive-lib-omni/base/AbstractCallback.sol";
import { IPayable } from "reactive-lib-omni/interfaces/IPayable.sol";
import { Vault } from "./Vault.sol";

/// @title Guardian — Wallet Sentinel 的回调执行合约（与 Vault 同链部署，如 Base Sepolia）
/// @notice Reactive 网络的回调代理把 WalletSentinel 的裁决送到这里：
///         放行 → 调 Vault.executeWithdrawal 执行转出；
///         拦截 → 调 Vault.freezeAndRefund 冻结金库并把被拦金额退回安全地址。
/// @dev 鉴权遵循 Omni 回调约定：回调 payload 的第一个参数是回调代理注入的「反应合约地址」，
///      本合约用 AbstractCallback.onlyCallbackSender 校验它必须等于 WalletSentinel 的地址，
///      任何其他来源伪造的回调都会被拒。Guardian 是 Vault 唯一认可的执行者（Vault.guardian）。
contract Guardian is AbstractCallback {
    /// @notice 受本 Guardian 驱动的金库。
    Vault public immutable vault;

    /// @notice 已执行一笔放行回调（与 Vault.WithdrawalExecuted 互为印证）。
    event WithdrawalApproved(uint256 indexed withdrawalId);

    /// @notice 已执行一笔拦截回调（reason 与 WalletSentinel 的原因码一致）。
    event WithdrawalBlocked(uint256 indexed withdrawalId, uint8 reason);

    error ZeroAddress();

    /// @param callbackProxy_ 本链回调代理地址（部署时按目标链官方地址填）。
    /// @param callbackSender_ WalletSentinel 在 Lasna 上的地址，只有它的回调会被接受。
    /// @param vault_ 金库合约。
    constructor(address callbackProxy_, address callbackSender_, Vault vault_)
        AbstractCallback(IPayable(payable(callbackProxy_)), callbackSender_)
    {
        if (address(vault_) == address(0)) revert ZeroAddress();
        vault = vault_;
    }

    /// @notice 放行回调。payload 第一个参数 callbackSender_ 由回调代理注入，不要手工伪造。
    /// @param callbackSender_ 注入的反应合约地址（必须等于 WalletSentinel）。
    /// @param withdrawalId_ 被放行的申请 id。
    function approveWithdrawal(address callbackSender_, uint256 withdrawalId_)
        external
        onlyServiceProvider
        onlyCallbackSender(callbackSender_)
    {
        emit WithdrawalApproved(withdrawalId_);
        vault.executeWithdrawal(withdrawalId_);
    }

    /// @notice 拦截回调：冻结金库并把被拦金额退回安全地址。
    /// @param callbackSender_ 注入的反应合约地址（必须等于 WalletSentinel）。
    /// @param withdrawalId_ 被拦截的申请 id。
    /// @param reason_ 拦截原因码（1=超单笔限额，2=不在白名单，3=超日累计限额）。
    function blockWithdrawal(address callbackSender_, uint256 withdrawalId_, uint8 reason_)
        external
        onlyServiceProvider
        onlyCallbackSender(callbackSender_)
    {
        emit WithdrawalBlocked(withdrawalId_, reason_);
        vault.freezeAndRefund(withdrawalId_, reason_);
    }
}
