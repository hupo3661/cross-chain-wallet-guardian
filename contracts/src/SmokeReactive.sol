// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { AbstractReactive } from "reactive-lib-omni/base/AbstractReactive.sol";
import { IReactive } from "reactive-lib-omni/interfaces/IReactive.sol";

/// @title SmokeReactive — 最小冒烟示例（非正式作品合约）
/// @notice 订阅指定源链合约的一个事件，react() 被系统合约调用时计数并记录最后一笔 txHash。
/// @dev 用途：验证工具链、订阅与 react() 回调路径能跑通；正式守卫逻辑后续另写合约。
contract SmokeReactive is AbstractReactive {
    uint256 public reactions;
    uint256 public lastTxHash;
    uint256 public lastOriginChainId;

    event Reacted(uint256 indexed txHash, uint256 count);

    constructor(uint256 originChainId_, address originContract_, uint256 topic0_) payable {
        SYSTEM.subscribe(
            originChainId_,
            originContract_,
            topic0_,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
    }

    function react(IReactive.LogRecord calldata log_) external onlySystem {
        reactions += 1;
        lastTxHash = log_.txHash;
        lastOriginChainId = log_.chainId;
        emit Reacted(log_.txHash, reactions);
    }
}
