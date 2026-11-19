// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Script } from "forge-std/Script.sol";
import { Vault } from "../src/Vault.sol";
import { WalletSentinel } from "../src/WalletSentinel.sol";
import { Guardian } from "../src/Guardian.sol";
import { MockToken } from "../test/mocks/MockToken.sol";

/// @notice Wallet Sentinel 的分链部署脚本（私钥经环境变量 PRIVATE_KEY 注入，绝不写进仓库）。
/// 部署顺序（docs/design.md 第 7 节）：Vault（源链）→ WalletSentinel（Lasna）→ Guardian（源链）→ 接线。
/// 因为三步分属两条链，本脚本拆成三个独立入口，分别用 --rpc-url 指定链后运行：
///   1) forge script script/DeployAll.s.sol:DeployVault      --rpc-url base_sepolia --broadcast
///   2) forge script script/DeployAll.s.sol:DeploySentinel   --rpc-url lasna        --broadcast
///   3) forge script script/DeployAll.s.sol:DeployGuardian   --rpc-url base_sepolia --broadcast
///   4) forge script script/DeployAll.s.sol:WireAll          --rpc-url base_sepolia --broadcast （源链侧接线）
///      forge script script/DeployAll.s.sol:WireSentinel     --rpc-url lasna        --broadcast （Lasna 侧接线）
///
/// 环境变量：
///   PRIVATE_KEY        部署者私钥（必填，钱包 0x2075...6ed）
///   DEMO_MODE          =1 时先部署一只 MockToken 当金库资产（演示用），否则必须给 ASSET
///   ASSET              金库持有的 ERC-20 地址（DEMO_MODE=0 时必填）
///   SAFE_ADDRESS       拦截退款的安全地址（默认 = 部署者地址）
///   SINGLE_LIMIT       单笔限额（默认 1000 * 10^18，与 MockToken 18 位精度对齐）
///   DAILY_LIMIT        日累计限额（默认 2500 * 10^18）
///   WHITELIST          初始白名单，逗号分隔地址（默认 = 部署者地址；部署后用 Vault 事件继续同步）
///   ORIGIN_CHAIN_ID    源链 chainId（默认 84532 = Base Sepolia）
///   VAULT_ADDRESS      第 2/3/4 步必填：第 1 步部署出的 Vault 地址
///   SENTINEL_ADDRESS   第 3/5 步必填：第 2 步部署出的 WalletSentinel 地址
///   GUARDIAN_ADDRESS   第 4/5 步必填：第 3 步部署出的 Guardian 地址
///   CALLBACK_PROXY     第 3 步必填：源链官方回调代理地址（Reactive 官方文档「Callback Proxy」表，
///                      Base Sepolia 一行）。未核实前不要猜地址——部署 Guardian 前必须先查官方文档确认。
///   SENTINEL_FUND      第 2 步给 Sentinel 的初始 lREACT（默认 0.5 ether；欠费会静默停摆，演示前查 debt==0）

function _parseWhitelist(string memory raw) pure returns (address[] memory list) {
    // 极简逗号分隔解析：统计逗号数量后逐段切分。输入来自部署者环境变量，格式可控。
    bytes memory b = bytes(raw);
    uint256 count = 1;
    for (uint256 i = 0; i < b.length; i++) {
        if (b[i] == ",") count++;
    }
    list = new address[](count);
    uint256 idx = 0;
    uint256 start = 0;
    for (uint256 i = 0; i <= b.length; i++) {
        if (i == b.length || b[i] == ",") {
            bytes memory part = new bytes(i - start);
            for (uint256 j = 0; j < part.length; j++) {
                part[j] = b[start + j];
            }
            list[idx++] = _parseAddress(string(part));
            start = i + 1;
        }
    }
}

function _parseAddress(string memory s) pure returns (address) {
    bytes memory b = bytes(s);
    require(b.length == 42 && b[0] == "0" && (b[1] == "x" || b[1] == "X"), "bad address in WHITELIST");
    uint160 result = 0;
    for (uint256 i = 2; i < 42; i++) {
        uint8 c = uint8(b[i]);
        uint8 v;
        if (c >= 48 && c <= 57) v = c - 48;
        else if (c >= 97 && c <= 102) v = c - 87;
        else if (c >= 65 && c <= 70) v = c - 55;
        else revert("bad hex char in WHITELIST");
        result = result * 16 + v;
    }
    return address(result);
}

/// @notice 第 1 步（源链）：部署金库资产（演示模式）与 Vault，并把初始策略（白名单）写进 Vault 真值。
contract DeployVault is Script {
    function run() external returns (Vault vault, address asset) {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        bool demo = vm.envOr("DEMO_MODE", uint256(1)) == 1;
        address safe = vm.envOr("SAFE_ADDRESS", deployer);
        uint256 singleLimit = vm.envOr("SINGLE_LIMIT", uint256(1000 ether));
        uint256 dailyLimit = vm.envOr("DAILY_LIMIT", uint256(2500 ether));
        address[] memory whitelist = _parseWhitelist(vm.envOr("WHITELIST", vm.toString(deployer)));

        vm.startBroadcast(pk);
        if (demo) {
            MockToken token = new MockToken();
            asset = address(token);
        } else {
            asset = vm.envAddress("ASSET");
        }
        vault = new Vault(asset, safe, singleLimit, dailyLimit);
        // 初始白名单逐个写入 Vault（每次写入都发 WhitelistUpdated 事件；
        // Sentinel 部署在后、订阅从其部署区块开始，早于它的事件不会被回放，
        // 因此初始名单同时作为 Sentinel 构造参数传入，两边在演示开始前用断言核对一致）。
        for (uint256 i = 0; i < whitelist.length; i++) {
            vault.setWhitelisted(whitelist[i], true);
        }
        vm.stopBroadcast();
    }
}

/// @notice 第 2 步（Lasna）：部署 WalletSentinel 并预充 lREACT。部署即开始订阅 Vault 事件。
contract DeploySentinel is Script {
    function run() external returns (WalletSentinel sentinel) {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        uint256 originChainId = vm.envOr("ORIGIN_CHAIN_ID", uint256(84_532));
        address vault = vm.envAddress("VAULT_ADDRESS");
        uint256 singleLimit = vm.envOr("SINGLE_LIMIT", uint256(1000 ether));
        uint256 dailyLimit = vm.envOr("DAILY_LIMIT", uint256(2500 ether));
        address[] memory whitelist = _parseWhitelist(vm.envOr("WHITELIST", vm.toString(deployer)));
        uint256 fund = vm.envOr("SENTINEL_FUND", uint256(0.5 ether));

        vm.startBroadcast(pk);
        sentinel = new WalletSentinel{ value: fund }(originChainId, vault, address(0), singleLimit, dailyLimit, whitelist);
        vm.stopBroadcast();
    }
}

/// @notice 第 3 步（源链）：部署 Guardian。CALLBACK_PROXY 必须是官方文档里源链对应的回调代理地址。
contract DeployGuardian is Script {
    function run() external returns (Guardian guardian) {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address callbackProxy = vm.envAddress("CALLBACK_PROXY");
        address sentinel = vm.envAddress("SENTINEL_ADDRESS");
        Vault vault = Vault(vm.envAddress("VAULT_ADDRESS"));

        vm.startBroadcast(pk);
        guardian = new Guardian(callbackProxy, sentinel, vault);
        vm.stopBroadcast();
    }
}

/// @notice 第 4 步（源链）：Vault.setGuardian(guardian)。
contract WireAll is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        Vault vault = Vault(vm.envAddress("VAULT_ADDRESS"));
        address guardian = vm.envAddress("GUARDIAN_ADDRESS");

        vm.startBroadcast(pk);
        vault.setGuardian(guardian);
        vm.stopBroadcast();
    }
}

/// @notice 第 5 步（Lasna）：WalletSentinel.setGuardian(guardian)，接线完成。
/// 接线后立刻核对：Sentinel 的 singleLimit/dailyLimit/whitelisted 镜像与 Vault 真值一致（见 RUNBOOK）。
contract WireSentinel is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        WalletSentinel sentinel = WalletSentinel(payable(vm.envAddress("SENTINEL_ADDRESS")));
        address guardian = vm.envAddress("GUARDIAN_ADDRESS");

        vm.startBroadcast(pk);
        sentinel.setGuardian(guardian);
        vm.stopBroadcast();
    }
}
