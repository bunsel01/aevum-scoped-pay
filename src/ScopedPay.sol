// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @notice EIP-3009 (USDC-style) signed transfers. tUSD8 on Aevum implements this.
interface IERC3009 {
    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;
}

/// @title ScopedPay
/// @notice Session-scoped tUSD8 invoice payments for merchants and AI agents on Aevum.
///
/// A merchant (owner) registers payees, creates exact-amount one-time invoices and
/// grants payment sessions to agents (or any payer). A session is a scoped, capped,
/// expiring, instantly revocable payment credential: every settlement must fit the
/// session's per-transaction cap and total cap, and must settle an existing invoice
/// for its exact amount, to its fixed payee, once, before its deadline.
///
/// Money always flows payer -> payee. The contract never custodies funds: the
/// allowance path pulls straight from payer to payee, and the gasless EIP-3009 path
/// pulls to this contract and forwards to the payee inside the same transaction.
/// There is no admin sweep function — the owner can never move anyone's funds
/// outside an exact invoice settlement. No upgradeability.
///
/// Security model: checks-effects-interactions everywhere, ReentrancyGuard on every
/// fund-moving path, custom errors with plain-language names, pause blocks
/// settlements but never blocks revocation or reads. Targets Aevum testnet
/// (chain 44005, Shanghai EVM) and tUSD8 (6 decimals, EIP-2612 + EIP-3009).
contract ScopedPay is Ownable, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ------------------------------------------------------------------------
    // Types
    // ------------------------------------------------------------------------

    /// @notice A one-time, exact-amount invoice.
    struct Invoice {
        address payee;
        uint256 amount;
        uint64 deadline;
        bool exists;
        bool paid;
        bool refunded;
        bool revoked;
        address payer;
        uint64 paidAt;
    }

    /// @notice A scoped payment session held by one agent address.
    struct Session {
        uint256 id;
        uint256 perTxCap;
        uint256 totalCap;
        uint256 spent;
        uint64 expiry;
        bool active;
    }

    /// @notice Public read view of a settled (or unsettled) invoice.
    struct Payment {
        address payer;
        address payee;
        uint256 amount;
        uint64 paidAt;
        bool paid;
        bool refunded;
    }

    // ------------------------------------------------------------------------
    // State
    // ------------------------------------------------------------------------

    /// @notice The stablecoin settled by this contract (tUSD8 on Aevum).
    IERC20 public immutable token;

    /// @notice Optional designated relayer for gasless settlements. Zero address
    ///         means anyone may relay (the signature itself authorizes the payment).
    address public relayer;

    /// @notice Confirmation-of-Payee registry: keccak256(name) -> payee address.
    mapping(bytes32 nameHash => address payee) private _payees;

    /// @notice invoiceId -> invoice. invoiceId = keccak256(merchant, orderRef, nonce).
    mapping(bytes32 invoiceId => Invoice) private _invoices;

    /// @notice agent -> current session (one live session per agent; re-grant replaces).
    mapping(address agent => Session) private _sessions;

    /// @notice Monotonic session counter; each grant mints a new session id.
    uint256 private _sessionCounter;

    // ------------------------------------------------------------------------
    // Events (the on-chain audit trail)
    // ------------------------------------------------------------------------

    event PayeeRegistered(bytes32 indexed nameHash, string name, address indexed payee);
    event InvoiceCreated(bytes32 indexed invoiceId, address indexed payee, uint256 amount, uint64 deadline);
    event InvoiceRevoked(bytes32 indexed invoiceId);
    event SessionGranted(
        address indexed agent, uint256 indexed sessionId, uint256 perTxCap, uint256 totalCap, uint64 expiry
    );
    event SessionRevoked(address indexed agent, uint256 indexed sessionId);
    event InvoicePaid(
        bytes32 indexed invoiceId,
        address indexed payer,
        address indexed payee,
        uint256 amount,
        uint256 sessionId
    );
    event InvoiceRefunded(
        bytes32 indexed invoiceId, address indexed payer, address indexed payee, uint256 amount
    );
    event RelayerSet(address indexed relayer);

    // ------------------------------------------------------------------------
    // Errors
    // ------------------------------------------------------------------------

    error ZeroAddress();
    error ZeroAmount();
    error EmptyName();
    error InvoiceAlreadyExists(bytes32 invoiceId);
    error InvoiceNotFound(bytes32 invoiceId);
    error InvoiceAlreadyPaid(bytes32 invoiceId);
    error InvoiceAlreadyRevoked(bytes32 invoiceId);
    error InvoiceIsRevoked(bytes32 invoiceId);
    error InvoiceExpired(bytes32 invoiceId);
    error InvoiceNotPaid(bytes32 invoiceId);
    error InvoiceAlreadyRefunded(bytes32 invoiceId);
    error InvoiceDeadlineInPast();
    error SessionInactive(address agent);
    error SessionExpired(address agent);
    error PerTxCapExceeded(uint256 amount, uint256 perTxCap);
    error TotalCapExceeded(uint256 spentAfter, uint256 totalCap);
    error InvalidCaps();
    error SessionExpiryInPast();
    error NotPayee(address caller);
    error AuthorizationWindowTooLong(uint256 windowSeconds);
    error OnlyRelayer(address caller);

    // ------------------------------------------------------------------------
    // Constructor
    // ------------------------------------------------------------------------

    /// @param token_ The tUSD8 token contract.
    /// @param owner_ The merchant admin (deployer or a merchant address).
    constructor(IERC20 token_, address owner_) Ownable(owner_) {
        if (address(token_) == address(0) || owner_ == address(0)) revert ZeroAddress();
        token = token_;
    }

    // ------------------------------------------------------------------------
    // Payee registry (Confirmation of Payee)
    // ------------------------------------------------------------------------

    /// @notice Register (or update) a human-readable payee name -> address mapping.
    /// @dev Resolve the name with `resolvePayee` before paying, and display it
    ///      to the payer before they sign — "check who you're paying".
    function registerPayee(string calldata name, address payee) external onlyOwner {
        if (bytes(name).length == 0) revert EmptyName();
        if (payee == address(0)) revert ZeroAddress();
        bytes32 nameHash = keccak256(bytes(name));
        _payees[nameHash] = payee;
        emit PayeeRegistered(nameHash, name, payee);
    }

    /// @notice The registered address for a name hash, or zero if unregistered.
    function payeeOf(bytes32 nameHash) external view returns (address) {
        return _payees[nameHash];
    }

    /// @notice The registered address for a name, or zero if unregistered.
    function resolvePayee(string calldata name) external view returns (address) {
        return _payees[keccak256(bytes(name))];
    }

    // ------------------------------------------------------------------------
    // Invoices
    // ------------------------------------------------------------------------

    /// @notice Create a one-time invoice. `invoiceId` must be unguessable,
    ///         e.g. keccak256(merchant, orderRef, nonce).
    function createInvoice(bytes32 invoiceId, address payee, uint256 amount, uint64 deadline)
        external
        onlyOwner
    {
        if (_invoices[invoiceId].exists) revert InvoiceAlreadyExists(invoiceId);
        if (payee == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (deadline <= block.timestamp) revert InvoiceDeadlineInPast();
        _invoices[invoiceId] = Invoice({
            payee: payee,
            amount: amount,
            deadline: deadline,
            exists: true,
            paid: false,
            refunded: false,
            revoked: false,
            payer: address(0),
            paidAt: 0
        });
        emit InvoiceCreated(invoiceId, payee, amount, deadline);
    }

    /// @notice Cancel an unpaid invoice. A paid invoice can never be revoked;
    ///         use `refundInvoice` for paid ones.
    function revokeInvoice(bytes32 invoiceId) external onlyOwner {
        Invoice storage invoice = _invoices[invoiceId];
        if (!invoice.exists) revert InvoiceNotFound(invoiceId);
        if (invoice.paid) revert InvoiceAlreadyPaid(invoiceId);
        if (invoice.revoked) revert InvoiceAlreadyRevoked(invoiceId);
        invoice.revoked = true;
        emit InvoiceRevoked(invoiceId);
    }

    // ------------------------------------------------------------------------
    // Sessions (scoped session keys)
    // ------------------------------------------------------------------------

    /// @notice Grant (or replace) a payment session for `agent`. A re-grant starts
    ///         a fresh session: new id, `spent` reset to zero.
    /// @dev `totalCap` must be at least `perTxCap`, otherwise the session could
    ///      never pay anything. `expiry` must be in the future.
    function grantSession(address agent, uint256 perTxCap, uint256 totalCap, uint64 expiry)
        external
        onlyOwner
    {
        if (agent == address(0)) revert ZeroAddress();
        if (perTxCap == 0 || totalCap < perTxCap) revert InvalidCaps();
        if (expiry <= block.timestamp) revert SessionExpiryInPast();
        uint256 sessionId = ++_sessionCounter;
        _sessions[agent] = Session({
            id: sessionId, perTxCap: perTxCap, totalCap: totalCap, spent: 0, expiry: expiry, active: true
        });
        emit SessionGranted(agent, sessionId, perTxCap, totalCap, expiry);
    }

    /// @notice Instantly revoke an agent's session. Works even while paused.
    function revokeSession(address agent) external onlyOwner {
        _revokeSession(agent);
    }

    /// @notice An agent can kill its own session at any time. Works even while paused.
    function selfRevoke() external {
        _revokeSession(msg.sender);
    }

    function _revokeSession(address agent) private {
        Session storage session = _sessions[agent];
        if (!session.active) revert SessionInactive(agent);
        session.active = false;
        emit SessionRevoked(agent, session.id);
    }

    // ------------------------------------------------------------------------
    // Settlement — allowance path
    // ------------------------------------------------------------------------

    /// @notice Settle an invoice with a tUSD8 allowance. The payer must have
    ///         approved this contract for at least the invoice amount.
    /// @dev Funds move payer -> payee directly; this contract never holds them.
    function payInvoice(bytes32 invoiceId) external nonReentrant whenNotPaused {
        Invoice storage invoice = _invoices[invoiceId];
        Session storage session = _settleable(invoiceId, invoice, msg.sender);
        _recordPayment(invoice, session, msg.sender);
        token.safeTransferFrom(msg.sender, invoice.payee, invoice.amount);
        emit InvoicePaid(invoiceId, msg.sender, invoice.payee, invoice.amount, session.id);
    }

    // ------------------------------------------------------------------------
    // Settlement — gasless EIP-3009 path
    // ------------------------------------------------------------------------

    /// @notice Settle an invoice gaslessly: the payer signed a tUSD8
    ///         `ReceiveWithAuthorization` off-chain and a relayer submits it.
    /// @dev The signed nonce MUST be `authorizationNonce(invoiceId)` — that binds
    ///      the signature to this invoice, so it cannot be replayed against any
    ///      other invoice. The signed `to` MUST be this contract and the signed
    ///      `value` MUST be the invoice's exact amount; the token enforces both.
    ///      The signature window is capped at 1 hour. Funds are pulled to this
    ///      contract and forwarded to the payee inside the same transaction.
    function payInvoiceWithAuthorization(
        bytes32 invoiceId,
        address from,
        uint256 validAfter,
        uint256 validBefore,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external nonReentrant whenNotPaused {
        if (relayer != address(0) && msg.sender != relayer) revert OnlyRelayer(msg.sender);
        if (validBefore - validAfter > 3600) {
            revert AuthorizationWindowTooLong(validBefore - validAfter);
        }
        _payWithAuthorization(invoiceId, from, validAfter, validBefore, v, r, s);
    }

    /// @dev Shared settlement core for the gasless path. Storage pointers are
    ///      scoped inside a block so the token call below stays within the
    ///      stack limit.
    function _payWithAuthorization(
        bytes32 invoiceId,
        address from,
        uint256 validAfter,
        uint256 validBefore,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) private {
        uint256 amount;
        address payee;
        uint256 sessionId;
        {
            Invoice storage invoice = _invoices[invoiceId];
            Session storage session = _settleable(invoiceId, invoice, from);
            _recordPayment(invoice, session, from);
            amount = invoice.amount;
            payee = invoice.payee;
            sessionId = session.id;
        }
        _receiveAuthorization(invoiceId, from, amount, validAfter, validBefore, v, r, s);
        token.safeTransfer(payee, amount);
        emit InvoicePaid(invoiceId, from, payee, amount, sessionId);
    }

    /// @dev Pulls the exact invoice amount from `from` via EIP-3009. The nonce
    ///      binds the signature to this invoice; the token enforces the signed
    ///      value, window and one-time use.
    function _receiveAuthorization(
        bytes32 invoiceId,
        address from,
        uint256 amount,
        uint256 validAfter,
        uint256 validBefore,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) private {
        IERC3009(address(token))
            .receiveWithAuthorization(
                from, address(this), amount, validAfter, validBefore, authorizationNonce(invoiceId), v, r, s
            );
    }

    /// @notice The EIP-3009 nonce a payer must sign to settle `invoiceId`
    ///         through this contract.
    function authorizationNonce(bytes32 invoiceId) public view returns (bytes32) {
        return keccak256(abi.encode(address(this), invoiceId));
    }

    // ------------------------------------------------------------------------
    // Refunds
    // ------------------------------------------------------------------------

    /// @notice Refund a paid invoice: the payee (who received the funds) must
    ///         have approved this contract for the exact amount; the funds are
    ///         pulled back to the original payer. Only the payee can trigger it,
    ///         only once, and only for a paid invoice.
    function refundInvoice(bytes32 invoiceId) external nonReentrant whenNotPaused {
        Invoice storage invoice = _invoices[invoiceId];
        if (!invoice.exists) revert InvoiceNotFound(invoiceId);
        if (!invoice.paid) revert InvoiceNotPaid(invoiceId);
        if (invoice.refunded) revert InvoiceAlreadyRefunded(invoiceId);
        if (msg.sender != invoice.payee) revert NotPayee(msg.sender);
        invoice.refunded = true;
        token.safeTransferFrom(invoice.payee, invoice.payer, invoice.amount);
        emit InvoiceRefunded(invoiceId, invoice.payer, invoice.payee, invoice.amount);
    }

    // ------------------------------------------------------------------------
    // Admin: relayer + pause
    // ------------------------------------------------------------------------

    /// @notice Designate (or clear, with the zero address) the relayer allowed
    ///         to submit gasless settlements. Zero means anyone may relay.
    function setRelayer(address relayer_) external onlyOwner {
        relayer = relayer_;
        emit RelayerSet(relayer_);
    }

    /// @notice Pause settlements and refunds. Revocation and reads keep working.
    function pause() external onlyOwner {
        _pause();
    }

    /// @notice Resume settlements and refunds.
    function unpause() external onlyOwner {
        _unpause();
    }

    // ------------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------------

    /// @notice Full invoice state, or an empty invoice (`exists == false`) if unknown.
    function invoiceOf(bytes32 invoiceId) external view returns (Invoice memory) {
        return _invoices[invoiceId];
    }

    /// @notice Payment receipt for an invoice: who paid, how much, when.
    function paymentOf(bytes32 invoiceId) external view returns (Payment memory) {
        Invoice storage invoice = _invoices[invoiceId];
        return Payment({
            payer: invoice.payer,
            payee: invoice.payee,
            amount: invoice.amount,
            paidAt: invoice.paidAt,
            paid: invoice.paid,
            refunded: invoice.refunded
        });
    }

    /// @notice Current session for an agent (zero id / inactive if none granted).
    function sessionOf(address agent) external view returns (Session memory) {
        return _sessions[agent];
    }

    // ------------------------------------------------------------------------
    // Internal settlement checks (shared by both payment paths)
    // ------------------------------------------------------------------------

    /// @dev Validates invoice + session for `payer`. Reverts with a descriptive
    ///      error on the first failing guard. Returns the payer's session.
    function _settleable(bytes32 invoiceId, Invoice storage invoice, address payer)
        private
        view
        returns (Session storage session)
    {
        if (!invoice.exists) revert InvoiceNotFound(invoiceId);
        if (invoice.paid) revert InvoiceAlreadyPaid(invoiceId);
        if (invoice.revoked) revert InvoiceIsRevoked(invoiceId);
        if (block.timestamp > invoice.deadline) revert InvoiceExpired(invoiceId);
        session = _sessions[payer];
        if (!session.active) revert SessionInactive(payer);
        if (block.timestamp > session.expiry) revert SessionExpired(payer);
        if (invoice.amount > session.perTxCap) {
            revert PerTxCapExceeded(invoice.amount, session.perTxCap);
        }
        if (session.spent + invoice.amount > session.totalCap) {
            revert TotalCapExceeded(session.spent + invoice.amount, session.totalCap);
        }
    }

    /// @dev Effects of a settlement: mark the invoice paid and charge the session.
    ///      Called before any external token call (checks-effects-interactions).
    function _recordPayment(Invoice storage invoice, Session storage session, address payer) private {
        invoice.paid = true;
        invoice.payer = payer;
        invoice.paidAt = uint64(block.timestamp);
        session.spent += invoice.amount;
    }
}
