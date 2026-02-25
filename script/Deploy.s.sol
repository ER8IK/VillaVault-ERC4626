// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console} from "forge-std/Script.sol";
import {VillaVault} from "../src/VillaVault.sol";

contract DeployVillaVault is Script {
    // ── Sepolia ────────────────────────────────────────────────
    address constant SEPOLIA_USDT       = 0x658DAE0F3388892692A213494E1CbB04844Df0A3;
    address constant SEPOLIA_MAPLE_POOL = 0x7679CBe9aE66298114AC6dAC73487B63ac023c0b;

    // ── Shared ─────────────────────────────────────────────────
    address constant FEE_RECIPIENT      = 0xe9D4dD7646C604930C9843D49e5f6DBDF6AA523B;

    // Initial cap: 1,000,000 USDT (6 decimals)
    uint256 constant INITIAL_MAX_POOL   = 1_000_000 * 1e6;

    function run() external {
        address deployer = vm.envAddress("DEPLOYER_ADDRESS");
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");

        console.log("Deployer:", deployer);
        console.log("Chain ID:", block.chainid);

        address usdt;
        address maplePool;

        if (block.chainid == 11155111) {
            // Sepolia
            usdt = SEPOLIA_USDT;
            maplePool = SEPOLIA_MAPLE_POOL;
            console.log("Deploying to Sepolia...");
        } else {
            revert("Unsupported chain add mainnet addresses before deploying to mainnet");
        }

        vm.startBroadcast(deployerKey);

        VillaVault vault = new VillaVault(
            usdt,
            maplePool,
            FEE_RECIPIENT,
            INITIAL_MAX_POOL,
            deployer
        );

        console.log("VillaVault deployed at:", address(vault));
        console.log("  asset():", vault.asset());
        console.log("  maplePool:", address(vault.maplePool()));
        console.log("  feeRecipient:", vault.feeRecipient());
        console.log("  maxPoolAmount:", vault.maxPoolAmount());

        vm.stopBroadcast();
    }
}
