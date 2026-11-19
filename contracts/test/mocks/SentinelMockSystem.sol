// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "reactive-lib-omni/interfaces/ISystemContract.sol";

/// @title SentinelMockSystem — 本地测试用的 Reactive 系统合约替身，etch 到 0x8888…8888。
/// @notice 实现被测合约实际用到的系统合约子集：subscribe / unsubscribe / debt / requestCallbackV_1_0。
/// @dev 回调仿真：requestCallbackV_1_0 被调用时，默认立即「送达」——按 Omni 回调约定，
///      把 payload 第一个参数（占位 address(0)）覆写为请求方（反应合约）地址，
///      然后以配置的 gas 上限调用目标合约，从而在单机 Foundry 环境里跑通
///      「事件 → react() → 回调 → 目标链执行」的完整闭环。
///      deliverDisabled 置 true 时只记录不送达（用于断言回调请求本身的参数）。
///      注意：etch 只复制代码不复制存储，本替身的所有开关都以「零值 = 默认行为」设计，
///      保证 etch 后的 0x8888… 地址开箱即是自动送达模式。
contract SentinelMockSystem {
    /// @notice 最近一次回调请求的各字段（分开存，便于测试读取）。
    uint256 public lastCallbackChainId;
    address public lastCallbackRecipient;
    uint64 public lastCallbackGasLimit;
    bytes public lastCallbackPayload;
    address public lastCallbackRequester;

    /// @notice 累计收到的回调请求数。
    uint256 public callbackCount;

    /// @notice true = 只记录回调请求、不实际送达。零值 false = 自动送达（etch 后的默认行为）。
    bool public deliverDisabled;

    function subscribe(uint256, address, uint256, uint256, uint256, uint256) external {}

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external {}

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    function setDeliverDisabled(bool disabled_) external {
        deliverDisabled = disabled_;
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory config_) external {
        callbackCount += 1;
        lastCallbackChainId = config_.chainId;
        lastCallbackRecipient = config_.recipient;
        lastCallbackGasLimit = config_.gasLimit;
        lastCallbackPayload = config_.payload;
        lastCallbackRequester = msg.sender;

        if (deliverDisabled) {
            return;
        }

        bytes memory payload = config_.payload;
        address requester = msg.sender;
        // payload 内存布局：长度字（32B）之后是 4B selector，紧接着第一个参数的 32B 字。
        // 把第一个参数覆写为请求方地址，模拟回调代理的注入行为。
        assembly {
            mstore(add(payload, 0x24), requester)
        }
        (bool ok, bytes memory err) = config_.recipient.call{ gas: config_.gasLimit }(payload);
        if (!ok) {
            assembly {
                revert(add(err, 32), mload(err))
            }
        }
    }
}
