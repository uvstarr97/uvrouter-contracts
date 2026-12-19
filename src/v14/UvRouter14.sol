// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {UvExecutor14} from "./UvExecutor14.sol";

/// @title UvRouter14
/// @notice Exact-input swaps whose calls are made by UvExecutor14.
/// @dev The input comes only from a Permit2 witness transfer, msg.value, or msg.sender's allowance, and
///      goes straight to the executor. This contract makes no call a swap's parameters choose: it calls
///      only Permit2, the executor, the wrapped native token, the recipient (native payout) and, on the
///      swap's tokens, balanceOf, transfer and transferFrom from msg.sender. It takes the fee from the
///      output it receives, delivers the rest and
///      checks minOut on the recipient's balance change across that delivery. Holds nothing between
///      transactions.
///      The owner can only pause new swaps and, after TIMELOCK, change the fee recipient or transfer
///      ownership. It cannot change fees or move tokens.
contract UvRouter14 {
    /// @dev `ref` is an opaque tag: signed and emitted, never read.
    struct SwapParams {
        address tokenOut;
        uint256 minOut;
        address recipient;
        bool unwrapNative;
        uint256 feeBps;
        UvExecutor14.Step[] steps;
        bytes32 ref;
    }

    struct Core {
        address tokenIn;
        uint256 amountIn;
        address tokenOut;
        uint256 minOut;
        address recipient;
        bool unwrapNative;
        uint256 feeBps;
        bytes32 ref;
        address payer;
    }

    string public constant VERSION = "1.4.0";
    uint256 public constant MAX_FEE_BPS = 100;
    /// @notice Delay between queueing an owner change and executing it, and the window to execute it.
    uint256 public constant TIMELOCK = 48 hours;
    uint256 public constant GRACE = 14 days;
    uint8 public constant SET_FEE_RECIPIENT = 0;
    uint8 public constant TRANSFER_OWNERSHIP = 1;

    /// @dev EIP-712 lists referenced types alphabetically: Step < Swap < TokenPermissions.
    string public constant STEP_TYPE =
        "Step(address target,address tokenIn,address tokenOut,uint256 amount,uint8 pay,bool share,uint16 patch,bytes data)";
    bytes32 public constant STEP_TYPEHASH = keccak256(bytes(STEP_TYPE));
    string public constant SWAP_TYPE =
        "Swap(address tokenOut,uint256 minOut,address recipient,bool unwrapNative,uint256 feeBps,Step[] steps,bytes32 ref)";
    string public constant WITNESS_TYPE = string.concat(SWAP_TYPE, STEP_TYPE);
    bytes32 public constant WITNESS_TYPEHASH = keccak256(bytes(WITNESS_TYPE));
    /// @dev The tail Permit2 appends to its own PermitWitnessTransferFrom type.
    string public constant WITNESS_TYPE_STRING =
        string.concat("Swap witness)", STEP_TYPE, SWAP_TYPE, "TokenPermissions(address token,uint256 amount)");

    /// @notice The fee: `feeBps` (MIN_FEE_BPS..MAX_FEE_BPS) of the output this contract delivers, rounded
    ///         up, to `feeRecipient`. Output a step sends elsewhere pays no fee.
    uint256 public immutable MIN_FEE_BPS;
    ISignatureTransfer public immutable PERMIT2;
    IWETH public immutable WNATIVE;
    UvExecutor14 public immutable EXECUTOR;

    address public owner;
    address public pendingOwner;
    address public feeRecipient;
    bool public paused;
    /// @notice Queued change id => earliest execution time.
    mapping(bytes32 id => uint256) public readyAt;

    bool private transient _locked;

    event Swapped(
        address indexed payer,
        address indexed recipient,
        bytes32 indexed ref,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 received,
        uint256 feeBps,
        uint256 fee
    );
    event PausedSet(bool paused);
    event ChangeQueued(bytes32 indexed id, uint8 kind, address account, uint256 readyAt);
    event ChangeCancelled(bytes32 indexed id);
    event ChangeExecuted(bytes32 indexed id);
    event FeeRecipientSet(address feeRecipient);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error Reentrancy();
    error BadConfig();
    error BadPath();
    error BadRecipient();
    error BadToken();
    error ZeroMinOut();
    error Expired();
    error NoOutput();
    error TooLittleReceived(uint256 received, uint256 minOut);
    error TransferFailed(address token);
    error NativeTransferFailed();
    error NotWNative();
    error FeeOutOfRange(uint256 feeBps);
    error Paused();
    error NotOwner();
    error BadChange();
    error NotReady(bytes32 id);

    constructor(address permit2, address executor, address feeRecipient_, address owner_, uint256 minFeeBps) {
        if (permit2.code.length == 0 || executor.code.length == 0 || owner_ == address(0)) revert BadConfig();
        if (minFeeBps == 0 || minFeeBps > MAX_FEE_BPS) revert BadConfig();
        // Catches an executor built for another router, Permit2 or native token.
        if (UvExecutor14(payable(executor)).ROUTER() != address(this)) revert BadConfig();
        if (UvExecutor14(payable(executor)).PERMIT2() != permit2) revert BadConfig();
        MIN_FEE_BPS = minFeeBps;
        PERMIT2 = ISignatureTransfer(permit2);
        EXECUTOR = UvExecutor14(payable(executor));
        WNATIVE = IWETH(address(UvExecutor14(payable(executor)).WNATIVE()));
        if (!_validFeeRecipient(feeRecipient_, executor)) revert BadConfig();
        feeRecipient = feeRecipient_;
        emit FeeRecipientSet(feeRecipient_);
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
    }

    modifier nonReentrant() {
        if (_locked) revert Reentrancy();
        _locked = true;
        _;
        _locked = false;
    }

    modifier whenNotPaused() {
        if (paused) revert Paused();
        _;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ------------------------------------------------------------------ swaps

    /// @notice Swap authorised by `signer`'s Permit2 witness signature over every parameter. Anyone may submit it.
    function swapWithPermit2(
        ISignatureTransfer.PermitTransferFrom calldata permit,
        address signer,
        SwapParams calldata p,
        bytes calldata signature
    ) external nonReentrant whenNotPaused returns (uint256) {
        Core memory c = _core(permit.permitted.token, permit.permitted.amount, p, signer);
        _check(c);
        PERMIT2.permitWitnessTransferFrom(
            permit,
            ISignatureTransfer.SignatureTransferDetails({to: address(EXECUTOR), requestedAmount: c.amountIn}),
            signer,
            witnessHash(p),
            WITNESS_TYPE_STRING,
            signature
        );
        return _swap(c, p.steps);
    }

    /// @notice Swap msg.value of native coin. The caller gets any refund, as wrapped native.
    function swapNative(SwapParams calldata p, uint256 deadline)
        external
        payable
        nonReentrant
        whenNotPaused
        returns (uint256)
    {
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > deadline) revert Expired();
        Core memory c = _core(address(WNATIVE), msg.value, p, msg.sender);
        _check(c);
        WNATIVE.deposit{value: msg.value}();
        _transfer(address(WNATIVE), address(EXECUTOR), msg.value);
        return _swap(c, p.steps);
    }

    /// @notice Swap `amountIn` of `tokenIn` the caller approved to this contract. The caller gets any refund.
    /// @dev Pulls from msg.sender only. Permit2 is refused as tokenIn.
    function swapWithAllowance(address tokenIn, uint256 amountIn, SwapParams calldata p, uint256 deadline)
        external
        nonReentrant
        whenNotPaused
        returns (uint256)
    {
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > deadline) revert Expired();
        if (tokenIn == address(PERMIT2)) revert BadToken();
        Core memory c = _core(tokenIn, amountIn, p, msg.sender);
        _check(c);
        _transferFrom(tokenIn, msg.sender, address(EXECUTOR), amountIn);
        return _swap(c, p.steps);
    }

    /// @notice EIP-712 `hashStruct(Swap)`, the Permit2 witness of a swap.
    function witnessHash(SwapParams calldata p) public pure returns (bytes32) {
        uint256 n = p.steps.length;
        bytes32[] memory h = new bytes32[](n);
        for (uint256 i; i < n; ++i) {
            UvExecutor14.Step calldata s = p.steps[i];
            h[i] = keccak256(
                abi.encode(
                    STEP_TYPEHASH, s.target, s.tokenIn, s.tokenOut, s.amount, s.pay, s.share, s.patch, keccak256(s.data)
                )
            );
        }
        return keccak256(
            abi.encode(
                WITNESS_TYPEHASH,
                p.tokenOut,
                p.minOut,
                p.recipient,
                p.unwrapNative,
                p.feeBps,
                keccak256(abi.encodePacked(h)),
                p.ref
            )
        );
    }

    function _core(address tokenIn, uint256 amountIn, SwapParams calldata p, address payer)
        private
        pure
        returns (Core memory)
    {
        return Core(tokenIn, amountIn, p.tokenOut, p.minOut, p.recipient, p.unwrapNative, p.feeBps, p.ref, payer);
    }

    function _check(Core memory c) private view {
        if (c.amountIn == 0) revert NoOutput();
        if (c.minOut == 0) revert ZeroMinOut();
        if (c.feeBps < MIN_FEE_BPS || c.feeBps > MAX_FEE_BPS) revert FeeOutOfRange(c.feeBps);
        if (c.recipient == address(0) || c.recipient == address(this) || c.recipient == address(EXECUTOR)) {
            revert BadRecipient();
        }
        if (c.tokenIn == address(0) || c.tokenOut == address(0) || c.tokenIn == c.tokenOut) revert BadPath();
        if (c.unwrapNative && c.tokenOut != address(WNATIVE)) revert BadPath();
    }

    function _swap(Core memory c, UvExecutor14.Step[] calldata s) private returns (uint256 received) {
        address[] memory tokens = EXECUTOR.run(c.tokenIn, c.tokenOut, s);

        uint256 out = _balanceOf(c.tokenOut, address(this));
        if (out == 0) revert NoOutput();
        uint256 fee = _feeOf(out, c.feeBps);
        _transfer(c.tokenOut, feeRecipient, fee);
        received = _deliver(c, out - fee);
        if (received < c.minOut) revert TooLittleReceived(received, c.minOut);

        // Unswapped input goes back as it came; anything else was swapped into, so it pays the fee.
        for (uint256 i; i < tokens.length; ++i) {
            address t = tokens[i];
            if (t == c.tokenOut) continue;
            _refund(t, c.payer, t == c.tokenIn ? 0 : c.feeBps);
        }
        emit Swapped(c.payer, c.recipient, c.ref, c.tokenIn, c.tokenOut, c.amountIn, received, c.feeBps, fee);
    }

    function _deliver(Core memory c, uint256 net) private returns (uint256 received) {
        if (c.unwrapNative) {
            uint256 before = c.recipient.balance;
            WNATIVE.withdraw(net);
            (bool ok,) = c.recipient.call{value: net}("");
            if (!ok) revert NativeTransferFailed();
            return c.recipient.balance - before;
        }
        uint256 b = _balanceOf(c.tokenOut, c.recipient);
        _transfer(c.tokenOut, c.recipient, net);
        return _balanceOf(c.tokenOut, c.recipient) - b;
    }

    function _feeOf(uint256 amount, uint256 feeBps) private pure returns (uint256) {
        return (amount * feeBps + 9_999) / 10_000;
    }

    function _refund(address token, address payer, uint256 feeBps) private {
        uint256 left = _balanceOf(token, address(this));
        if (left == 0) return;
        uint256 fee = feeBps == 0 ? 0 : _feeOf(left, feeBps);
        if (fee != 0) _transfer(token, feeRecipient, fee);
        _transfer(token, payer, left - fee);
    }

    // ------------------------------------------------------------------ owner

    /// @notice Stops new swaps. The contract holds no funds between transactions, so nothing is frozen.
    function setPaused(bool p) external onlyOwner {
        paused = p;
        emit PausedSet(p);
    }

    /// @notice Queues a change, executable by the owner from TIMELOCK to TIMELOCK + GRACE after now.
    function queueChange(uint8 kind, address account) external onlyOwner returns (bytes32 id) {
        _validChange(kind, account);
        id = changeId(kind, account);
        if (readyAt[id] != 0) revert BadChange();
        // forge-lint: disable-next-line(block-timestamp)
        uint256 t = block.timestamp + TIMELOCK;
        readyAt[id] = t;
        emit ChangeQueued(id, kind, account, t);
    }

    function cancelChange(bytes32 id) external onlyOwner {
        if (readyAt[id] == 0) revert BadChange();
        delete readyAt[id];
        emit ChangeCancelled(id);
    }

    function executeChange(uint8 kind, address account) external onlyOwner {
        bytes32 id = changeId(kind, account);
        uint256 t = readyAt[id];
        // forge-lint: disable-next-line(block-timestamp)
        if (t == 0 || block.timestamp < t || block.timestamp > t + GRACE) revert NotReady(id);
        delete readyAt[id];
        _validChange(kind, account);
        if (kind == SET_FEE_RECIPIENT) {
            feeRecipient = account;
            emit FeeRecipientSet(account);
        } else {
            pendingOwner = account;
            emit OwnershipTransferStarted(owner, account);
        }
        emit ChangeExecuted(id);
    }

    /// @notice Immediate: withdraws an ownership transfer that has not been accepted.
    function clearPendingOwner() external onlyOwner {
        if (pendingOwner == address(0)) revert BadChange();
        emit OwnershipTransferStarted(owner, address(0));
        pendingOwner = address(0);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    /// @notice Irreversible. Cannot be renounced while paused.
    function renounceOwnership() external onlyOwner {
        if (paused) revert Paused();
        emit OwnershipTransferred(owner, address(0));
        owner = address(0);
        pendingOwner = address(0);
    }

    function changeId(uint8 kind, address account) public pure returns (bytes32) {
        return keccak256(abi.encode(kind, account));
    }

    function _validChange(uint8 kind, address account) private view {
        if (account == address(0) || kind > TRANSFER_OWNERSHIP) revert BadChange();
        if (kind == SET_FEE_RECIPIENT && !_validFeeRecipient(account, address(EXECUTOR))) revert BadChange();
    }

    function _validFeeRecipient(address a, address executor) private view returns (bool) {
        return a != address(0) && a != executor && a != address(this);
    }

    receive() external payable {
        if (msg.sender != address(WNATIVE)) revert NotWNative();
    }

    // ------------------------------------------------------------------ tokens

    /// @dev Tolerates tokens that return nothing.
    function _transfer(address token, address to, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool))) || token.code.length == 0) {
            revert TransferFailed(token);
        }
    }

    /// @dev Only ever called with `from` = msg.sender.
    function _transferFrom(address token, address from, address to, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.transferFrom, (from, to, amount)));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool))) || token.code.length == 0) {
            revert TransferFailed(token);
        }
    }

    function _balanceOf(address token, address who) private view returns (uint256) {
        return IERC20(token).balanceOf(who);
    }
}

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
}

interface IWETH {
    function deposit() external payable;
    function withdraw(uint256) external;
}
