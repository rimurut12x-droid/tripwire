// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";

/// @notice Minimal stand-in for the Reactive system contract at 0x8888...8888.
/// Records subscriptions and callback requests so tests can replay them.
contract MockSystem {
    struct Sub {
        uint256 chainId;
        address target;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
        address subscriber;
    }

    Sub[] public subs;
    ISystemContract.CallbackConfiguration_V_1_0[] internal _callbacks;
    address[] internal _callbackSenders;

    receive() external payable {}

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    function subscribe(uint256 c, address t, uint256 t0, uint256 t1, uint256 t2, uint256 t3) external {
        subs.push(Sub(c, t, t0, t1, t2, t3, msg.sender));
    }

    function unsubscribe(uint256 c, address t, uint256 t0, uint256 t1, uint256 t2, uint256 t3) external {
        for (uint256 i = 0; i < subs.length; i++) {
            Sub memory s = subs[i];
            if (
                s.subscriber == msg.sender && s.chainId == c && s.target == t && s.topic0 == t0 && s.topic1 == t1
                    && s.topic2 == t2 && s.topic3 == t3
            ) {
                subs[i] = subs[subs.length - 1];
                subs.pop();
                return;
            }
        }
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory config_) external {
        _callbacks.push(config_);
        _callbackSenders.push(msg.sender);
    }

    function subCount() external view returns (uint256) {
        return subs.length;
    }

    function callbackCount() external view returns (uint256) {
        return _callbacks.length;
    }

    function callbackAt(uint256 i)
        external
        view
        returns (ISystemContract.CallbackConfiguration_V_1_0 memory cfg, address sender)
    {
        return (_callbacks[i], _callbackSenders[i]);
    }

    function clearCallbacks() external {
        delete _callbacks;
        delete _callbackSenders;
    }

    function isSubscribed(address subscriber, uint256 c, address t, uint256 t0) external view returns (bool) {
        for (uint256 i = 0; i < subs.length; i++) {
            Sub memory s = subs[i];
            if (s.subscriber == subscriber && s.chainId == c && s.target == t && s.topic0 == t0) return true;
        }
        return false;
    }
}
