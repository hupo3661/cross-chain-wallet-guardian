// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { SmokeReactive } from "../src/SmokeReactive.sol";
import { IReactive } from "reactive-lib-omni/interfaces/IReactive.sol";

/// @notice 本地测试用的系统合约替身，etch 到 0x8888... 地址。
contract MockSystem {
    function subscribe(uint256, address, uint256, uint256, uint256, uint256) external {}
    function debt(address) external pure returns (uint256) { return 0; }
}

contract SmokeReactiveTest is Test {
    address internal constant SYSTEM_ADDR = 0x8888888888888888888888888888888888888888;
    SmokeReactive internal smoke;

    function setUp() public {
        MockSystem mock = new MockSystem();
        vm.etch(SYSTEM_ADDR, address(mock).code);
        smoke = new SmokeReactive(84532, address(0xBEEF), uint256(keccak256("Ping(uint256)")));
    }

    function _log() internal pure returns (IReactive.LogRecord memory log_) {
        log_.chainId = 84532;
        log_.contractAddress = address(0xBEEF);
        log_.txHash = 12345;
    }

    function test_react_counts_when_system_calls() public {
        vm.prank(SYSTEM_ADDR);
        smoke.react(_log());
        assertEq(smoke.reactions(), 1);
        assertEq(smoke.lastTxHash(), 12345);
        assertEq(smoke.lastOriginChainId(), 84532);
    }

    function test_react_reverts_for_non_system() public {
        vm.expectRevert();
        smoke.react(_log());
    }
}
