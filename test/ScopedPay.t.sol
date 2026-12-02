// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {ScopedPay} from "../src/ScopedPay.sol";
import {MockUSD8} from "./mocks/MockUSD8.sol";
import {Signing} from "./Signing.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

/// @notice Unit tests for ScopedPay against a local MockUSD8 (same domain, 6 decimals).
/// Every happy path and revert case from BUILD-PLAN §3 is covered.
contract ScopedPayTest is Test {
    MockUSD8 internal token;
    ScopedPay internal pay;

    address internal owner = makeAddr("owner");
    address internal merchant = makeAddr("merchant");
    address internal agent = makeAddr("agent");
    uint256 internal agentPk = 0xA11CE;
    address internal relayer = makeAddr("relayer");
    address internal stranger = makeAddr("stranger");

    bytes32 internal constant INVOICE_A = keccak256("invoice-A");
    bytes32 internal constant INVOICE_B = keccak256("invoice-B");
    bytes32 internal constant INVOICE_C = keccak256("invoice-C");

    uint256 internal constant ONE = 1_000_000; // 1.00 tUSD8 (6 decimals)
    uint64 internal constant DEADLINE = 1_000_000_000; // far future vs test time
    uint64 internal constant EXPIRY = 1_000_000_000;

    function setUp() public {
        agent = vm.addr(agentPk);
        token = new MockUSD8();
        vm.prank(owner);
        pay = new ScopedPay(IERC20(address(token)), owner);

        // Fund the agent with 1,000 tUSD8.
        token.mint(agent, 1_000 * ONE);
        // Fund the merchant so refunds are possible.
        token.mint(merchant, 1_000 * ONE);

        vm.startPrank(owner);
        pay.registerPayee("Acme Store", merchant);
        pay.createInvoice(INVOICE_A, merchant, ONE, DEADLINE);
        pay.createInvoice(INVOICE_B, merchant, 2 * ONE, DEADLINE);
        pay.createInvoice(INVOICE_C, merchant, ONE / 2, DEADLINE);
        pay.grantSession(agent, 5 * ONE, 10 * ONE, EXPIRY);
        vm.stopPrank();

        // Agent approves ScopedPay to pull its funds (allowance path).
        vm.prank(agent);
        token.approve(address(pay), type(uint256).max);
    }

    // ------------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------------

    function _signAuth(bytes32 invoiceId, uint256 value, uint256 validAfter, uint256 validBefore)
        internal
        view
        returns (uint8 v, bytes32 r, bytes32 s)
    {
        return Signing.signReceive(
            vm,
            agentPk,
            token.DOMAIN_SEPARATOR(),
            Signing.Auth({
                from: agent,
                to: address(pay),
                value: value,
                validAfter: validAfter,
                validBefore: validBefore,
                nonce: pay.authorizationNonce(invoiceId)
            })
        );
    }

    // ------------------------------------------------------------------------
    // Happy paths
    // ------------------------------------------------------------------------

    function test_registerPayee_resolvesName() public view {
        assertEq(pay.resolvePayee("Acme Store"), merchant);
        assertEq(pay.payeeOf(keccak256(bytes("Acme Store"))), merchant);
        assertEq(pay.resolvePayee("Nobody"), address(0));
    }

    function test_payInvoice_allowancePath() public {
        uint256 merchantBefore = token.balanceOf(merchant);
        vm.prank(agent);
        pay.payInvoice(INVOICE_A);

        assertEq(token.balanceOf(merchant), merchantBefore + ONE);
        assertEq(token.balanceOf(agent), 1_000 * ONE - ONE);

        ScopedPay.Payment memory p = pay.paymentOf(INVOICE_A);
        assertTrue(p.paid);
        assertEq(p.payer, agent);
        assertEq(p.payee, merchant);
        assertEq(p.amount, ONE);
        assertEq(p.paidAt, uint64(block.timestamp));

        ScopedPay.Session memory s = pay.sessionOf(agent);
        assertEq(s.spent, ONE);
        assertTrue(s.active);
    }

    function test_payInvoiceWithAuthorization_gaslessPath() public {
        (uint8 v, bytes32 r, bytes32 s) = _signAuth(INVOICE_A, ONE, 0, block.timestamp + 600);

        uint256 merchantBefore = token.balanceOf(merchant);
        vm.prank(relayer); // anyone (or the designated relayer) may submit
        pay.payInvoiceWithAuthorization(INVOICE_A, agent, 0, block.timestamp + 600, v, r, s);

        assertEq(token.balanceOf(merchant), merchantBefore + ONE);
        assertEq(token.balanceOf(agent), 1_000 * ONE - ONE);
        assertTrue(pay.paymentOf(INVOICE_A).paid);
        assertEq(pay.sessionOf(agent).spent, ONE);
        // The EIP-3009 nonce is consumed on the token.
        assertTrue(token.authorizationState(agent, pay.authorizationNonce(INVOICE_A)));
    }

    function test_refundInvoice_payeeReturnsFunds() public {
        vm.prank(agent);
        pay.payInvoice(INVOICE_A);

        // Payee approves ScopedPay to pull the refund.
        vm.prank(merchant);
        token.approve(address(pay), ONE);

        uint256 agentBefore = token.balanceOf(agent);
        vm.prank(merchant);
        pay.refundInvoice(INVOICE_A);

        assertEq(token.balanceOf(agent), agentBefore + ONE);
        assertTrue(pay.paymentOf(INVOICE_A).refunded);
    }

    function test_revokeSession_ownerInstant() public {
        vm.prank(owner);
        pay.revokeSession(agent);
        assertFalse(pay.sessionOf(agent).active);

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.SessionInactive.selector, agent));
        pay.payInvoice(INVOICE_A);
    }

    function test_selfRevoke_agentKillsOwnSession() public {
        vm.prank(agent);
        pay.selfRevoke();
        assertFalse(pay.sessionOf(agent).active);

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.SessionInactive.selector, agent));
        pay.payInvoice(INVOICE_A);
    }

    function test_revokeInvoice_unpaidOnly() public {
        vm.prank(owner);
        pay.revokeInvoice(INVOICE_B);

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.InvoiceIsRevoked.selector, INVOICE_B));
        pay.payInvoice(INVOICE_B);
    }

    function test_regrantSession_resetsSpentAndId() public {
        vm.prank(agent);
        pay.payInvoice(INVOICE_A);
        uint256 firstId = pay.sessionOf(agent).id;

        vm.prank(owner);
        pay.grantSession(agent, 5 * ONE, 10 * ONE, EXPIRY);

        ScopedPay.Session memory s = pay.sessionOf(agent);
        assertEq(s.spent, 0);
        assertTrue(s.id > firstId);
        assertTrue(s.active);
    }

    function test_setRelayer_restrictsGaslessSubmission() public {
        vm.prank(owner);
        pay.setRelayer(relayer);

        (uint8 v, bytes32 r, bytes32 s) = _signAuth(INVOICE_A, ONE, 0, block.timestamp + 600);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.OnlyRelayer.selector, stranger));
        pay.payInvoiceWithAuthorization(INVOICE_A, agent, 0, block.timestamp + 600, v, r, s);

        vm.prank(relayer);
        pay.payInvoiceWithAuthorization(INVOICE_A, agent, 0, block.timestamp + 600, v, r, s);
        assertTrue(pay.paymentOf(INVOICE_A).paid);
    }

    // ------------------------------------------------------------------------
    // Reverts — invoices
    // ------------------------------------------------------------------------

    function test_revert_doublePayment() public {
        vm.prank(agent);
        pay.payInvoice(INVOICE_A);

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.InvoiceAlreadyPaid.selector, INVOICE_A));
        pay.payInvoice(INVOICE_A);
    }

    function test_revert_expiredInvoice() public {
        vm.warp(DEADLINE + 1);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.InvoiceExpired.selector, INVOICE_A));
        pay.payInvoice(INVOICE_A);
    }

    function test_revert_unknownInvoice() public {
        bytes32 ghost = keccak256("ghost");
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.InvoiceNotFound.selector, ghost));
        pay.payInvoice(ghost);
    }

    function test_revert_createDuplicateInvoice() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.InvoiceAlreadyExists.selector, INVOICE_A));
        pay.createInvoice(INVOICE_A, merchant, ONE, DEADLINE);
    }

    function test_revert_createInvoiceZeroAmount() public {
        vm.prank(owner);
        vm.expectRevert(ScopedPay.ZeroAmount.selector);
        pay.createInvoice(keccak256("zero"), merchant, 0, DEADLINE);
    }

    function test_revert_createInvoiceDeadlineInPast() public {
        vm.prank(owner);
        vm.expectRevert(ScopedPay.InvoiceDeadlineInPast.selector);
        pay.createInvoice(keccak256("past"), merchant, ONE, uint64(block.timestamp));
    }

    function test_revert_revokePaidInvoice() public {
        vm.prank(agent);
        pay.payInvoice(INVOICE_A);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.InvoiceAlreadyPaid.selector, INVOICE_A));
        pay.revokeInvoice(INVOICE_A);
    }

    // ------------------------------------------------------------------------
    // Reverts — sessions / caps
    // ------------------------------------------------------------------------

    function test_revert_noSession() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.SessionInactive.selector, stranger));
        pay.payInvoice(INVOICE_A);
    }

    function test_revert_expiredSession() public {
        // Fresh invoice with a long deadline, session expiring soon: only the
        // session guard should fire.
        bytes32 invoiceId = keccak256("expiry-test");
        vm.prank(owner);
        pay.createInvoice(invoiceId, merchant, ONE, 2_000_000_000);
        vm.prank(owner);
        pay.grantSession(agent, 5 * ONE, 10 * ONE, uint64(block.timestamp + 100));
        vm.warp(block.timestamp + 101);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.SessionExpired.selector, agent));
        pay.payInvoice(invoiceId);
    }

    function test_revert_revokedSession() public {
        vm.prank(owner);
        pay.revokeSession(agent);

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.SessionInactive.selector, agent));
        pay.payInvoice(INVOICE_A);
    }

    function test_revert_perTxCapExceeded() public {
        // perTxCap is 5 tUSD8; grant a tighter session and pay the 2 tUSD8 invoice.
        vm.prank(owner);
        pay.grantSession(agent, ONE, 10 * ONE, EXPIRY);

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.PerTxCapExceeded.selector, 2 * ONE, ONE));
        pay.payInvoice(INVOICE_B);
    }

    function test_revert_totalCapExceeded() public {
        // totalCap 2.5 tUSD8: pay 2.00 (ok), then 1.00 would push spent to 3.00.
        vm.prank(owner);
        pay.grantSession(agent, 2 * ONE, 2_500_000, EXPIRY);

        vm.prank(agent);
        pay.payInvoice(INVOICE_B); // 2.00 spent

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.TotalCapExceeded.selector, 3 * ONE, 2_500_000));
        pay.payInvoice(INVOICE_A); // +1.00 -> 3.00 > 2.50
    }

    function test_revert_grantInvalidCaps() public {
        vm.prank(owner);
        vm.expectRevert(ScopedPay.InvalidCaps.selector);
        pay.grantSession(agent, 0, 10 * ONE, EXPIRY);

        vm.prank(owner);
        vm.expectRevert(ScopedPay.InvalidCaps.selector);
        pay.grantSession(agent, 5 * ONE, ONE, EXPIRY); // total < per-tx
    }

    function test_revert_grantExpiryInPast() public {
        vm.prank(owner);
        vm.expectRevert(ScopedPay.SessionExpiryInPast.selector);
        pay.grantSession(agent, ONE, ONE, uint64(block.timestamp));
    }

    function test_revert_revokeInactiveSession() public {
        vm.prank(owner);
        pay.revokeSession(agent);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.SessionInactive.selector, agent));
        pay.revokeSession(agent);
    }

    // ------------------------------------------------------------------------
    // Reverts — EIP-3009 gasless path
    // ------------------------------------------------------------------------

    function test_revert_replayedSignature_sameInvoice() public {
        (uint8 v, bytes32 r, bytes32 s) = _signAuth(INVOICE_A, ONE, 0, block.timestamp + 600);
        vm.prank(relayer);
        pay.payInvoiceWithAuthorization(INVOICE_A, agent, 0, block.timestamp + 600, v, r, s);

        // Same signature again: the invoice is already paid, and the token nonce
        // is consumed. The contract's AlreadyPaid guard fires first.
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.InvoiceAlreadyPaid.selector, INVOICE_A));
        pay.payInvoiceWithAuthorization(INVOICE_A, agent, 0, block.timestamp + 600, v, r, s);
    }

    function test_revert_signatureForDifferentInvoice() public {
        // Signature bound to INVOICE_A's nonce, submitted against INVOICE_B.
        (uint8 v, bytes32 r, bytes32 s) = _signAuth(INVOICE_A, ONE, 0, block.timestamp + 600);
        vm.prank(relayer);
        vm.expectRevert(MockUSD8.InvalidSignature.selector);
        pay.payInvoiceWithAuthorization(INVOICE_B, agent, 0, block.timestamp + 600, v, r, s);
    }

    function test_revert_signatureWrongAmount() public {
        // Signed value (0.50) differs from the invoice's exact amount (1.00):
        // the token rejects the signature because the contract passes the
        // invoice amount to receiveWithAuthorization.
        (uint8 v, bytes32 r, bytes32 s) = _signAuth(INVOICE_A, ONE / 2, 0, block.timestamp + 600);
        vm.prank(relayer);
        vm.expectRevert(MockUSD8.InvalidSignature.selector);
        pay.payInvoiceWithAuthorization(INVOICE_A, agent, 0, block.timestamp + 600, v, r, s);
    }

    function test_revert_authorizationWindowTooLong() public {
        uint256 validBefore = block.timestamp + 3601;
        (uint8 v, bytes32 r, bytes32 s) = _signAuth(INVOICE_A, ONE, 0, validBefore);
        vm.prank(relayer);
        vm.expectRevert(
            abi.encodeWithSelector(
                ScopedPay.AuthorizationWindowTooLong.selector,
                validBefore // validAfter is 0
            )
        );
        pay.payInvoiceWithAuthorization(INVOICE_A, agent, 0, validBefore, v, r, s);
    }

    function test_revert_expiredAuthorization() public {
        uint256 validBefore = block.timestamp + 600;
        (uint8 v, bytes32 r, bytes32 s) = _signAuth(INVOICE_A, ONE, 0, validBefore);
        vm.warp(block.timestamp + 601);
        vm.prank(relayer);
        vm.expectRevert(MockUSD8.AuthorizationExpired.selector);
        pay.payInvoiceWithAuthorization(INVOICE_A, agent, 0, validBefore, v, r, s);
    }

    // ------------------------------------------------------------------------
    // Reverts — refunds
    // ------------------------------------------------------------------------

    function test_revert_refundUnpaidInvoice() public {
        vm.prank(merchant);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.InvoiceNotPaid.selector, INVOICE_A));
        pay.refundInvoice(INVOICE_A);
    }

    function test_revert_refundTwice() public {
        vm.prank(agent);
        pay.payInvoice(INVOICE_A);
        vm.prank(merchant);
        token.approve(address(pay), 2 * ONE);

        vm.prank(merchant);
        pay.refundInvoice(INVOICE_A);

        vm.prank(merchant);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.InvoiceAlreadyRefunded.selector, INVOICE_A));
        pay.refundInvoice(INVOICE_A);
    }

    function test_revert_refundByNonPayee() public {
        vm.prank(agent);
        pay.payInvoice(INVOICE_A);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(ScopedPay.NotPayee.selector, stranger));
        pay.refundInvoice(INVOICE_A);
    }

    // ------------------------------------------------------------------------
    // Pause — blocks settlements, never blocks revocation or reads
    // ------------------------------------------------------------------------

    function test_pause_blocksSettlement_notRevocation() public {
        vm.prank(owner);
        pay.pause();

        vm.prank(agent);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        pay.payInvoice(INVOICE_A);

        // Revocation still works while paused.
        vm.prank(owner);
        pay.revokeSession(agent);
        assertFalse(pay.sessionOf(agent).active);

        // Reads still work while paused.
        assertEq(pay.resolvePayee("Acme Store"), merchant);
        assertFalse(pay.paymentOf(INVOICE_A).paid);

        vm.prank(owner);
        pay.unpause();

        // Fresh session needed (the old one was revoked); settlement works again.
        vm.prank(owner);
        pay.grantSession(agent, 5 * ONE, 10 * ONE, EXPIRY);
        vm.prank(agent);
        pay.payInvoice(INVOICE_A);
        assertTrue(pay.paymentOf(INVOICE_A).paid);
    }

    function test_pause_blocksRefund() public {
        vm.prank(agent);
        pay.payInvoice(INVOICE_A);
        vm.prank(merchant);
        token.approve(address(pay), ONE);

        vm.prank(owner);
        pay.pause();

        vm.prank(merchant);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        pay.refundInvoice(INVOICE_A);
    }

    // ------------------------------------------------------------------------
    // Access control — non-owner admin calls
    // ------------------------------------------------------------------------

    function test_revert_nonOwnerAdminCalls() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        pay.createInvoice(keccak256("x"), merchant, ONE, DEADLINE);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        pay.grantSession(stranger, ONE, ONE, EXPIRY);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        pay.revokeSession(agent);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        pay.registerPayee("Evil", stranger);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        pay.pause();
    }

    function test_revert_registerPayeeZeroAddress() public {
        vm.prank(owner);
        vm.expectRevert(ScopedPay.ZeroAddress.selector);
        pay.registerPayee("Nobody", address(0));
    }

    // ------------------------------------------------------------------------
    // Events
    // ------------------------------------------------------------------------

    function test_events_emitted() public {
        vm.prank(agent);
        vm.expectEmit(true, true, true, true, address(pay));
        emit ScopedPay.InvoicePaid(INVOICE_A, agent, merchant, ONE, 1);
        pay.payInvoice(INVOICE_A);
    }
}
