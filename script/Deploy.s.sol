// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {ScopedPay} from "../src/ScopedPay.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Deploy ScopedPay.
/// @dev Usage (dry run, no broadcast):
///      forge script script/Deploy.s.sol --rpc-url local
///      Usage (deploy to the local anvil fork — anvil account #0, local only):
///      PRIVATE_KEY=<anvil account 0 key, printed by anvil on startup> \
///        forge script script/Deploy.s.sol --rpc-url local --broadcast --legacy
///      Usage (deploy to Aevum testnet — OWNER step, Phase 2, after approval):
///      PRIVATE_KEY=<test deployer key> forge script script/Deploy.s.sol \
///        --rpc-url aevum --broadcast --legacy
///      Env: TUSD8 (default: the Aevum testnet address), OWNER (default: deployer),
///      PRIVATE_KEY (required for broadcast). Never put a real key in the shell
///      history — prefer a keystore (`cast wallet import`) for the real deploy.
contract Deploy is Script {
    address internal constant TUSD8_AEVUM = 0x456569838f1d43009A91ebA4263147Afd7233483;

    function run() external returns (ScopedPay) {
        address token = vm.envOr("TUSD8", TUSD8_AEVUM);
        uint256 deployerPk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerPk);
        address owner = vm.envOr("OWNER", deployer);

        vm.startBroadcast(deployerPk);
        ScopedPay pay = new ScopedPay(IERC20(token), owner);
        vm.stopBroadcast();

        console.log("ScopedPay deployed at:", address(pay));
        console.log("token:", token);
        console.log("owner:", owner);
        return pay;
    }
}
