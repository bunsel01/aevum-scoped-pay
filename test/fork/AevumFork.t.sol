// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ScopedPay} from "../../src/ScopedPay.sol";
import {Signing} from "../Signing.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Fork tests against the REAL tUSD8 on Aevum testnet (chain 44005).
/// Run with: `forge test --match-path test/fork/*`
/// (Skipped automatically if the Aevum RPC is unreachable.)
interface ITUSD8 is IERC20 {
    function name() external view returns (string memory);
    function symbol() external view returns (string memory);
    function decimals() external view returns (uint8);
    function DOMAIN_SEPARATOR() external view returns (bytes32);
    function authorizationState(address authorizer, bytes32 nonce) external view returns (bool);
}

contract AevumForkTest is Test {
    ITUSD8 internal constant TUSD8 = ITUSD8(0x456569838f1d43009A91ebA4263147Afd7233483);

    ScopedPay internal pay;
    address internal owner = makeAddr("owner");
    address internal merchant = makeAddr("merchant");
    uint256 internal agentPk = 0xA11CE;
    address internal agent;
    address internal relayer = makeAddr("relayer");

    bytes32 internal constant INVOICE = keccak256("fork-invoice");
    uint256 internal constant ONE = 1_000_000; // 1.00 tUSD8

    function setUp() public {
        agent = vm.addr(agentPk);
        vm.createSelectFork("aevum");
        vm.prank(owner);
        pay = new ScopedPay(IERC20(address(TUSD8)), owner);

        // Fund the agent with real tUSD8 on the fork (local state only).
        deal(address(TUSD8), agent, 100 * ONE);
        deal(address(TUSD8), merchant, 100 * ONE);

        vm.startPrank(owner);
        pay.registerPayee("Acme Store", merchant);
        pay.createInvoice(INVOICE, merchant, ONE, uint64(block.timestamp + 1 days));
        pay.grantSession(agent, 5 * ONE, 10 * ONE, uint64(block.timestamp + 1 days));
        vm.stopPrank();

        vm.prank(agent);
        TUSD8.approve(address(pay), type(uint256).max);
    }

    function test_fork_payInvoice_realTUSD8() public {
        uint256 merchantBefore = TUSD8.balanceOf(merchant);
        vm.prank(agent);
        pay.payInvoice(INVOICE);
        assertEq(TUSD8.balanceOf(merchant), merchantBefore + ONE);
        assertTrue(pay.paymentOf(INVOICE).paid);
        assertEq(pay.sessionOf(agent).spent, ONE);
    }

    function test_fork_payInvoiceWithAuthorization_realTUSD8() public {
        // The signed window must be <= 1 hour in total: start it a minute in
        // the past (clock-skew buffer) and end it 9 minutes from now.
        uint256 validAfter = block.timestamp - 60;
        uint256 validBefore = block.timestamp + 540;
        bytes32 nonce = pay.authorizationNonce(INVOICE);
        (uint8 v, bytes32 r, bytes32 s) = Signing.signReceive(
            vm,
            agentPk,
            TUSD8.DOMAIN_SEPARATOR(),
            Signing.Auth({
                from: agent,
                to: address(pay),
                value: ONE,
                validAfter: validAfter,
                validBefore: validBefore,
                nonce: nonce
            })
        );

        uint256 merchantBefore = TUSD8.balanceOf(merchant);
        vm.prank(relayer);
        pay.payInvoiceWithAuthorization(INVOICE, agent, validAfter, validBefore, v, r, s);

        assertEq(TUSD8.balanceOf(merchant), merchantBefore + ONE);
        assertTrue(pay.paymentOf(INVOICE).paid);
        assertTrue(TUSD8.authorizationState(agent, nonce));
    }

    function test_fork_tokenMeta() public view {
        assertEq(TUSD8.name(), "tUSD8");
        assertEq(TUSD8.symbol(), "tUSD8");
        assertEq(TUSD8.decimals(), 6);
        assertEq(TUSD8.balanceOf(agent), 100 * ONE);
    }
}
