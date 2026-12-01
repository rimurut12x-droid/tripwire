// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TripwireVault
/// @notice A per-chain wallet vault that can be frozen from any other chain within about a second.
///
/// One copy lives on every chain the user holds funds on. All copies report to the same
/// TripwireReactive contract on Reactive Network:
///  - `panic()` on any chain freezes this vault and, via Reactive, every sibling vault.
///  - Every withdrawal emits `Outflow`; Reactive sums outflows across all chains and freezes
///    everything if a rolling-window limit is exceeded (a drainer hitting several chains at once).
///  - `recover()` by the recovery key on any chain rotates the owner and unfreezes, and Reactive
///    replays the rotation on every sibling vault so the compromised key is dead everywhere.
///
/// Roles:
///  - owner:    day-to-day key; can withdraw while unfrozen and can panic.
///  - guardian: watcher key (hardware wallet, friend, monitoring bot); can only panic.
///  - recovery: cold key; can panic and can recover (rotate owner + unfreeze).
contract TripwireVault is AbstractCallback, ReentrancyGuard {
    using SafeERC20 for IERC20;

    error Unauthorized();
    error IsFrozen();
    error ZeroAddress();

    /// @notice Origin event: a user pressed the panic button on this chain.
    event Panic(uint256 indexed panicId, address indexed by, uint8 reason, uint64 timestamp, uint256 epoch);
    /// @notice Origin event: value left the vault. `asset` is address(0) for the native coin.
    event Outflow(address indexed asset, address indexed to, uint256 amount);
    /// @notice Origin event: the recovery key rotated the owner on this chain.
    event Recovered(address indexed newOwner, uint256 indexed epoch);
    /// @notice Destination event: a freeze arrived from Reactive Network.
    event Frozen(
        uint256 indexed panicId,
        uint256 indexed srcChainId,
        address indexed srcVault,
        uint8 reason,
        uint64 srcTimestamp,
        uint64 frozenAt
    );
    /// @notice Destination event: an owner rotation arrived from Reactive Network.
    event RecoveryApplied(address indexed newOwner, uint256 indexed epoch, uint256 srcChainId);
    event Deposited(address indexed from, uint256 amount);

    uint8 public constant REASON_MANUAL = 0;
    uint8 public constant REASON_VELOCITY = 1;

    address public owner;
    address public immutable guardian;
    address public immutable recovery;

    bool public frozen;
    /// @notice Increases on every recovery. Freezes and rotations from older epochs are ignored,
    /// so a message that was still in flight can never undo a newer recovery.
    uint256 public epoch;
    uint256 public panicNonce;

    constructor(IPayable callbackProxy_, address reactive_, address owner_, address guardian_, address recovery_)
        payable
        AbstractCallback(callbackProxy_, reactive_)
    {
        if (owner_ == address(0) || guardian_ == address(0) || recovery_ == address(0)) revert ZeroAddress();
        owner = owner_;
        guardian = guardian_;
        recovery = recovery_;
    }

    receive() external payable override {
        emit Deposited(msg.sender, msg.value);
    }

    // ------------------------------------------------------------------ owner

    function withdrawETH(address payable to, uint256 amount) external nonReentrant {
        _onlyOwnerUnfrozen();
        emit Outflow(address(0), to, amount);
        (bool ok,) = to.call{ value: amount }("");
        if (!ok) revert TransferFailed();
    }

    function withdrawToken(address token, address to, uint256 amount) external nonReentrant {
        _onlyOwnerUnfrozen();
        emit Outflow(token, to, amount);
        IERC20(token).safeTransfer(to, amount);
    }

    // ------------------------------------------------------------------ panic

    /// @notice Freeze this vault now and every sibling vault on other chains through Reactive Network.
    /// @return panicId Identifier carried through to the `Frozen` events on the other chains.
    function panic() external returns (uint256 panicId) {
        if (msg.sender != owner && msg.sender != guardian && msg.sender != recovery) revert Unauthorized();
        frozen = true;
        panicId = uint256(keccak256(abi.encode(block.chainid, address(this), ++panicNonce)));
        emit Panic(panicId, msg.sender, REASON_MANUAL, uint64(block.timestamp), epoch);
    }

    /// @notice Rotate the owner, unfreeze, and propagate the rotation to every sibling vault.
    function recover(address newOwner) external {
        if (msg.sender != recovery) revert Unauthorized();
        if (newOwner == address(0)) revert ZeroAddress();
        owner = newOwner;
        frozen = false;
        epoch += 1;
        emit Recovered(newOwner, epoch);
    }

    // -------------------------------------------------------------- callbacks

    /// @notice Callback from Reactive Network. First argument is overwritten by the network with the
    /// address of the reactive contract that requested it.
    function freeze(
        address reactive,
        uint256 panicId,
        uint256 srcChainId,
        address srcVault,
        uint8 reason,
        uint64 srcTimestamp,
        uint256 panicEpoch
    ) external onlyServiceProvider onlyCallbackSender(reactive) {
        if (panicEpoch < epoch) return; // stale: issued before the latest recovery
        frozen = true;
        emit Frozen(panicId, srcChainId, srcVault, reason, srcTimestamp, uint64(block.timestamp));
    }

    /// @notice Callback from Reactive Network replaying a recovery that happened on another chain.
    function applyRecovery(address reactive, address newOwner, uint256 newEpoch, uint256 srcChainId)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive)
    {
        if (newEpoch <= epoch || newOwner == address(0)) return;
        owner = newOwner;
        frozen = false;
        epoch = newEpoch;
        emit RecoveryApplied(newOwner, newEpoch, srcChainId);
    }

    /// @notice Settle any callback debt to the proxy from this contract's balance.
    function coverDebt() external {
        _coverDebt();
    }

    // -------------------------------------------------------------- internal

    function _onlyOwnerUnfrozen() internal view {
        if (msg.sender != owner) revert Unauthorized();
        if (frozen) revert IsFrozen();
    }
}
