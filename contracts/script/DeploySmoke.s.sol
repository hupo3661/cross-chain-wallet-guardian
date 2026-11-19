// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Script } from "forge-std/Script.sol";
import { SmokeReactive } from "../src/SmokeReactive.sol";

/// @notice 向 Lasna 测试网部署冒烟合约。私钥经环境变量 PRIVATE_KEY 注入，不写进仓库。
/// 环境变量：ORIGIN_CHAIN_ID（默认 84532 Base Sepolia）、ORIGIN_CONTRACT（占位源合约地址）、TOPIC0（订阅事件 topic0）
contract DeploySmoke is Script {
    function run() external returns (SmokeReactive deployed) {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        uint256 originChainId = vm.envOr("ORIGIN_CHAIN_ID", uint256(84532));
        address originContract = vm.envOr("ORIGIN_CONTRACT", address(0));
        uint256 topic0 = vm.envOr("TOPIC0", uint256(keccak256("WithdrawalRequested(address,address,uint256)")));

        vm.startBroadcast(pk);
        deployed = new SmokeReactive{ value: 0.05 ether }(originChainId, originContract, topic0);
        vm.stopBroadcast();
    }
}
