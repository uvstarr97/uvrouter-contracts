// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";

/// @title UvRouter15
/// @notice Exact-input swaps through an executor chosen by the caller. Takes the fee, pays the
///         recipient and enforces the minimum output.
/// @dev Tokens are pulled only from msg.sender or from the signer of a Permit2 transfer.
///      The owner can pause new swaps at once, and change the fee recipient or the owner after TIMELOCK.
contract UvRouter15 {
    /// @param minOut Least amount the recipient must receive, after the fee.
    /// @param unwrapNative Pay the output as native coin; tokenOut must be WNATIVE.
    /// @param feePpm Fee in parts per million, 100 = 1 bp. Taken from the output this contract
    ///        receives and from leftover tokens other than the input.
    /// @param executor Contract that makes the calls. A bad executor can keep the whole input and return only minOut.
    /// @param route Instructions for the executor. UvExecutor15 takes abi.encode(Step[]).
    /// @param ref Free tag, emitted in Swapped.
    struct SwapParams {
        address tokenOut;
        uint256 minOut;
        address recipient;
        bool unwrapNative;
        uint256 feePpm;
        address executor;
        bytes route;
        bytes32 ref;
    }

    struct Core {
        address tokenIn;
        uint256 amountIn;
        address tokenOut;
        uint256 minOut;
        address recipient;
        bool unwrapNative;
        uint256 feePpm;
        address executor;
        bytes32 ref;
        address payer;
    }

    string public constant VERSION = "1.5.0";
    /// @notice Highest fee, 1%.
    uint256 public constant MAX_FEE_PPM = 10_000;
    /// @notice Wait between queueing and executing a change.
    uint256 public constant TIMELOCK = 48 hours;
    /// @notice Time to execute a change once TIMELOCK has passed.
    uint256 public constant GRACE = 14 days;
    uint8 public constant SET_FEE_RECIPIENT = 0;
    uint8 public constant TRANSFER_OWNERSHIP = 1;

    string public constant WITNESS_TYPE =
        "Swap(address tokenOut,uint256 minOut,address recipient,bool unwrapNative,uint256 feePpm,address executor,bytes route,bytes32 ref)";
    bytes32 public constant WITNESS_TYPEHASH = keccak256(bytes(WITNESS_TYPE));
    string public constant WITNESS_TYPE_STRING =
        string.concat("Swap witness)", WITNESS_TYPE, "TokenPermissions(address token,uint256 amount)");

    /// @notice Lowest fee, in parts per million.
    uint256 public immutable MIN_FEE_PPM;
    ISignatureTransfer public immutable PERMIT2;
    IWETH public immutable WNATIVE;

    address public owner;
    address public pendingOwner;
    address public feeRecipient;
    bool public paused;
    /// @notice Earliest execution time of a queued change, 0 if none.
    mapping(bytes32 id => uint256) public readyAt;

    bool private transient _locked;

    event Swapped(
        address indexed payer,
        address indexed recipient,
        bytes32 indexed ref,
        address executor,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 received,
        uint256 feePpm,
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
    error BadExecutor();
    error BadToken();
    error ZeroMinOut();
    error Expired();
    error NoOutput();
    error TooLittleReceived(uint256 received, uint256 minOut);
    error TransferFailed(address token);
    error NativeTransferFailed();
    error NotWNative();
    error FeeOutOfRange(uint256 feePpm);
    error Paused();
    error NotOwner();
    error BadChange();
    error NotReady(bytes32 id);

    constructor(address permit2, address wnative, address feeRecipient_, address owner_, uint256 minFeePpm) {
        if (permit2.code.length == 0 || wnative.code.length == 0 || owner_ == address(0)) revert BadConfig();
        if (minFeePpm > MAX_FEE_PPM) revert BadConfig();
        MIN_FEE_PPM = minFeePpm;
        PERMIT2 = ISignatureTransfer(permit2);
        WNATIVE = IWETH(wnative);
        if (!_validFeeRecipient(feeRecipient_)) revert BadConfig();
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

    /// @notice Swap with the signer's Permit2 signature over the transfer and all swap parameters. Anyone may send it.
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
            ISignatureTransfer.SignatureTransferDetails({to: c.executor, requestedAmount: c.amountIn}),
            signer,
            witnessHash(p),
            WITNESS_TYPE_STRING,
            signature
        );
        return _swap(c, p.route);
    }

    /// @notice Swap msg.value of native coin. Unspent input is refunded as WNATIVE.
    function swapNative(SwapParams calldata p, uint256 deadline)
        external
        payable
        nonReentrant
        whenNotPaused
        returns (uint256)
    {
        if (block.timestamp > deadline) revert Expired();
        Core memory c = _core(address(WNATIVE), msg.value, p, msg.sender);
        _check(c);
        return _swap(c, p.route);
    }

    /// @notice Swap tokens the caller has approved to this contract. Unspent input is refunded to the caller.
    function swapWithAllowance(address tokenIn, uint256 amountIn, SwapParams calldata p, uint256 deadline)
        external
        nonReentrant
        whenNotPaused
        returns (uint256)
    {
        if (block.timestamp > deadline) revert Expired();
        if (tokenIn == address(PERMIT2)) revert BadToken();
        Core memory c = _core(tokenIn, amountIn, p, msg.sender);
        _check(c);
        _transferFrom(tokenIn, msg.sender, c.executor, amountIn);
        return _swap(c, p.route);
    }

    /// @notice EIP-712 struct hash of the swap, the witness in the Permit2 signature.
    function witnessHash(SwapParams calldata p) public pure returns (bytes32) {
        return keccak256(
            abi.encode(
                WITNESS_TYPEHASH,
                p.tokenOut,
                p.minOut,
                p.recipient,
                p.unwrapNative,
                p.feePpm,
                p.executor,
                keccak256(p.route),
                p.ref
            )
        );
    }

    function _core(address tokenIn, uint256 amountIn, SwapParams calldata p, address payer)
        private
        pure
        returns (Core memory)
    {
        return Core(
            tokenIn, amountIn, p.tokenOut, p.minOut, p.recipient, p.unwrapNative, p.feePpm, p.executor, p.ref, payer
        );
    }

    function _check(Core memory c) private view {
        if (c.amountIn == 0) revert NoOutput();
        if (c.minOut == 0) revert ZeroMinOut();
        if (c.feePpm < MIN_FEE_PPM || c.feePpm > MAX_FEE_PPM) revert FeeOutOfRange(c.feePpm);
        if (c.recipient == address(0) || c.recipient == address(this) || c.recipient == c.executor) {
            revert BadRecipient();
        }
        if (c.tokenIn == address(0) || c.tokenOut == address(0) || c.tokenIn == c.tokenOut) revert BadPath();
        if (c.unwrapNative && c.tokenOut != address(WNATIVE)) revert BadPath();
        if (IExecutor(c.executor).ROUTER() != address(this)) revert BadExecutor();
    }

    function _swap(Core memory c, bytes calldata route) private returns (uint256 received) {
        address[] memory tokens = IExecutor(c.executor).run{value: msg.value}(c.tokenIn, c.tokenOut, route);

        uint256 out = _balanceOf(c.tokenOut, address(this));
        if (out == 0) revert NoOutput();
        uint256 fee = _feeOf(out, c.feePpm);
        if (fee != 0) _transfer(c.tokenOut, feeRecipient, fee);
        received = _deliver(c, out - fee);
        if (received < c.minOut) revert TooLittleReceived(received, c.minOut);

        _refund(c.tokenIn, c.payer, 0);
        for (uint256 i; i < tokens.length; ++i) {
            address t = tokens[i];
            if (t != c.tokenOut && t != c.tokenIn) _refund(t, c.payer, c.feePpm);
        }
        emit Swapped(
            c.payer, c.recipient, c.ref, c.executor, c.tokenIn, c.tokenOut, c.amountIn, received, c.feePpm, fee
        );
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

    function _feeOf(uint256 amount, uint256 feePpm) private pure returns (uint256) {
        return (amount * feePpm + 999_999) / 1_000_000;
    }

    function _refund(address token, address payer, uint256 feePpm) private {
        uint256 left = _balanceOf(token, address(this));
        if (left == 0) return;
        uint256 fee = feePpm == 0 ? 0 : _feeOf(left, feePpm);
        if (fee != 0) _transfer(token, feeRecipient, fee);
        if (left != fee) _transfer(token, payer, left - fee);
    }

    /// @notice Stops or resumes new swaps.
    function setPaused(bool p) external onlyOwner {
        paused = p;
        emit PausedSet(p);
    }

    /// @notice Queues a new fee recipient (kind 0) or owner (kind 1).
    function queueChange(uint8 kind, address account) external onlyOwner returns (bytes32 id) {
        _validChange(kind, account);
        id = changeId(kind, account);
        if (readyAt[id] != 0) revert BadChange();
        uint256 t = block.timestamp + TIMELOCK;
        readyAt[id] = t;
        emit ChangeQueued(id, kind, account, t);
    }

    /// @notice Removes a queued change.
    function cancelChange(bytes32 id) external onlyOwner {
        if (readyAt[id] == 0) revert BadChange();
        delete readyAt[id];
        emit ChangeCancelled(id);
    }

    /// @notice Executes a queued change. A new owner must still call acceptOwnership.
    function executeChange(uint8 kind, address account) external onlyOwner {
        bytes32 id = changeId(kind, account);
        uint256 t = readyAt[id];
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

    /// @notice Withdraws an ownership transfer that was not accepted yet.
    function clearPendingOwner() external onlyOwner {
        if (pendingOwner == address(0)) revert BadChange();
        emit OwnershipTransferStarted(owner, address(0));
        pendingOwner = address(0);
    }

    /// @notice Completes the ownership transfer.
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    /// @notice Gives up ownership for good. Not possible while paused.
    function renounceOwnership() external onlyOwner {
        if (paused) revert Paused();
        emit OwnershipTransferred(owner, address(0));
        owner = address(0);
        pendingOwner = address(0);
    }

    /// @notice Id of a change in readyAt.
    function changeId(uint8 kind, address account) public pure returns (bytes32) {
        return keccak256(abi.encode(kind, account));
    }

    function _validChange(uint8 kind, address account) private view {
        if (account == address(0) || kind > TRANSFER_OWNERSHIP) revert BadChange();
        if (kind == SET_FEE_RECIPIENT && !_validFeeRecipient(account)) revert BadChange();
    }

    function _validFeeRecipient(address a) private view returns (bool) {
        return a != address(0) && a != address(this);
    }

    receive() external payable {
        if (msg.sender != address(WNATIVE)) revert NotWNative();
    }

    function _transfer(address token, address to, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool))) || token.code.length == 0) {
            revert TransferFailed(token);
        }
    }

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

interface IExecutor {
    function ROUTER() external view returns (address);
    function run(address tokenIn, address tokenOut, bytes calldata route)
        external
        payable
        returns (address[] memory tokens);
}

interface IWETH {
    function withdraw(uint256) external;
}
