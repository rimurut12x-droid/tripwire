// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";

/// @title TripwireReactive
/// @notice Lives on Reactive Network (Lasna). Watches every registered TripwireVault on every chain and:
///  1. relays a `Panic` on one chain into a `freeze` callback on every other chain;
///  2. sums `Outflow`s from all chains in a rolling window and freezes every vault when the
///     cross-chain total crosses the limit — something no single-chain vault can see on its own;
///  3. relays a `Recovered` owner rotation to every other chain.
contract TripwireReactive is AbstractReactive {
    error NotOwner();
    error VaultExists();

    struct Vault {
        uint256 chainId;
        address vault;
    }

    // keccak256 of the TripwireVault event signatures
    uint256 internal constant PANIC_TOPIC = uint256(keccak256("Panic(uint256,address,uint8,uint64,uint256)"));
    uint256 internal constant OUTFLOW_TOPIC = uint256(keccak256("Outflow(address,address,uint256)"));
    uint256 internal constant RECOVERED_TOPIC = uint256(keccak256("Recovered(address,uint256)"));

    uint8 internal constant REASON_VELOCITY = 1;
    uint64 public constant CALLBACK_GAS_LIMIT = 300_000;

    event VaultAdded(uint256 indexed chainId, address indexed vault);
    event AssetWeightSet(uint256 indexed chainId, address indexed asset, uint256 weight);
    event LimitSet(uint256 limit, uint256 window);
    event PanicRelayed(uint256 indexed panicId, uint256 indexed srcChainId, address indexed srcVault, uint256 fanout);
    event OutflowSeen(uint256 indexed chainId, address indexed vault, uint256 value, uint256 windowSpent);
    event VelocityTripped(uint256 indexed panicId, uint256 windowSpent, uint256 limit);
    event RecoveryRelayed(address indexed newOwner, uint256 indexed epoch, uint256 srcChainId, uint256 fanout);

    address public immutable owner;
    Vault[] internal _vaults;
    mapping(bytes32 => bool) public isVault;

    /// @notice Value per whole unit (1e18 scale) of an asset on a chain. 0 = not counted.
    mapping(bytes32 => uint256) public assetWeight;

    uint256 public limit;
    uint256 public window;
    uint256 public windowStart;
    uint256 public windowSpent;
    bool public trippedInWindow;
    uint256 public knownEpoch;

    uint256 public panicsRelayed;
    uint256 public trips;
    uint256 public recoveriesRelayed;

    constructor(uint256 limit_, uint256 window_) payable {
        owner = msg.sender;
        limit = limit_;
        window = window_;
        emit LimitSet(limit_, window_);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ------------------------------------------------------------------ admin

    function addVault(uint256 chainId, address vault) external onlyOwner {
        bytes32 key = _key(chainId, vault);
        if (isVault[key]) revert VaultExists();
        isVault[key] = true;
        _vaults.push(Vault(chainId, vault));
        SYSTEM.subscribe(chainId, vault, PANIC_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId, vault, OUTFLOW_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId, vault, RECOVERED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit VaultAdded(chainId, vault);
    }

    function setAssetWeight(uint256 chainId, address asset, uint256 weight) external onlyOwner {
        assetWeight[_key(chainId, asset)] = weight;
        emit AssetWeightSet(chainId, asset, weight);
    }

    function setLimit(uint256 limit_, uint256 window_) external onlyOwner {
        limit = limit_;
        window = window_;
        emit LimitSet(limit_, window_);
    }

    function coverDebt() external {
        _coverDebt();
    }

    function withdraw(address payable to, uint256 amount) external onlyOwner {
        (bool ok,) = to.call{ value: amount }("");
        if (!ok) revert TransferFailed();
    }

    function vaultCount() external view returns (uint256) {
        return _vaults.length;
    }

    function vaultAt(uint256 i) external view returns (uint256 chainId, address vault) {
        Vault memory v = _vaults[i];
        return (v.chainId, v.vault);
    }

    // ------------------------------------------------------------------ react

    function react(LogRecord calldata log_) external onlySystem {
        if (!isVault[_key(log_.chainId, log_.contractAddress)]) return;

        if (log_.topic0 == PANIC_TOPIC && log_.opCode == 3) {
            (uint8 reason, uint64 ts, uint256 panicEpoch) = abi.decode(log_.data, (uint8, uint64, uint256));
            uint256 fanout =
                _freezeAll(log_.topic1, log_.chainId, log_.contractAddress, reason, ts, panicEpoch, false);
            panicsRelayed++;
            emit PanicRelayed(log_.topic1, log_.chainId, log_.contractAddress, fanout);
        } else if (log_.topic0 == OUTFLOW_TOPIC && log_.opCode == 3) {
            _onOutflow(log_);
        } else if (log_.topic0 == RECOVERED_TOPIC && log_.opCode == 3) {
            _onRecovered(log_);
        }
    }

    function _onOutflow(LogRecord calldata log_) internal {
        uint256 w = assetWeight[_key(log_.chainId, address(uint160(log_.topic1)))];
        if (w == 0) return;
        uint256 amount = abi.decode(log_.data, (uint256));
        uint256 value = amount * w / 1e18;

        if (block.timestamp >= windowStart + window) {
            windowStart = block.timestamp;
            windowSpent = 0;
            trippedInWindow = false;
        }
        windowSpent += value;
        emit OutflowSeen(log_.chainId, log_.contractAddress, value, windowSpent);

        if (windowSpent > limit && !trippedInWindow) {
            trippedInWindow = true;
            trips++;
            uint256 panicId = uint256(keccak256(abi.encode(block.chainid, address(this), trips)));
            _freezeAll(
                panicId, log_.chainId, log_.contractAddress, REASON_VELOCITY, uint64(block.timestamp), knownEpoch, true
            );
            emit VelocityTripped(panicId, windowSpent, limit);
        }
    }

    function _onRecovered(LogRecord calldata log_) internal {
        address newOwner = address(uint160(log_.topic1));
        uint256 newEpoch = log_.topic2;
        if (newEpoch > knownEpoch) knownEpoch = newEpoch;
        // a successful recovery starts a clean slate
        windowStart = block.timestamp;
        windowSpent = 0;
        trippedInWindow = false;

        uint256 fanout;
        for (uint256 i = 0; i < _vaults.length; i++) {
            Vault memory v = _vaults[i];
            if (v.chainId == log_.chainId && v.vault == log_.contractAddress) continue;
            _callback(
                v,
                abi.encodeWithSignature(
                    "applyRecovery(address,address,uint256,uint256)", address(0), newOwner, newEpoch, log_.chainId
                )
            );
            fanout++;
        }
        recoveriesRelayed++;
        emit RecoveryRelayed(newOwner, newEpoch, log_.chainId, fanout);
    }

    function _freezeAll(
        uint256 panicId,
        uint256 srcChainId,
        address srcVault,
        uint8 reason,
        uint64 ts,
        uint256 panicEpoch,
        bool includeSource
    ) internal returns (uint256 fanout) {
        for (uint256 i = 0; i < _vaults.length; i++) {
            Vault memory v = _vaults[i];
            if (!includeSource && v.chainId == srcChainId && v.vault == srcVault) continue;
            _callback(
                v,
                abi.encodeWithSignature(
                    "freeze(address,uint256,uint256,address,uint8,uint64,uint256)",
                    address(0),
                    panicId,
                    srcChainId,
                    srcVault,
                    reason,
                    ts,
                    panicEpoch
                )
            );
            fanout++;
        }
    }

    function _callback(Vault memory v, bytes memory payload) internal {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: v.chainId, recipient: v.vault, gasLimit: CALLBACK_GAS_LIMIT, payload: payload
            })
        );
    }

    function _key(uint256 chainId, address a) internal pure returns (bytes32) {
        return keccak256(abi.encode(chainId, a));
    }
}
