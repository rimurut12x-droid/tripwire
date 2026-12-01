// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test, Vm } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import { MockSystem } from "./mocks/MockSystem.sol";
import { TripwireVault } from "../src/TripwireVault.sol";
import { TripwireReactive } from "../src/TripwireReactive.sol";

contract TestToken is ERC20 {
    constructor() ERC20("Test USD", "tUSD") {
        _mint(msg.sender, 1_000_000e18);
    }
}

contract TripwireTest is Test {
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    uint256 constant BASE = 84532;
    uint256 constant UNI = 1301;

    MockSystem sys;
    TripwireReactive rc;
    TripwireVault vaultA; // lives on "Base Sepolia"
    TripwireVault vaultB; // lives on "Unichain Sepolia"
    TestToken token;

    address proxy = makeAddr("callbackProxy");
    address owner = makeAddr("owner");
    address guardian = makeAddr("guardian");
    address recovery = makeAddr("recovery");
    address attacker = makeAddr("attacker");
    address newOwner = makeAddr("newOwner");

    mapping(address => uint256) chainOf;

    function setUp() public {
        vm.etch(SYSTEM, address(new MockSystem()).code);
        sys = MockSystem(payable(SYSTEM));

        rc = new TripwireReactive(1 ether, 1 hours);

        // vaults are deployed after the reactive contract (deployment order from the docs)
        vaultA = new TripwireVault(IPayable(payable(proxy)), address(rc), owner, guardian, recovery);
        vaultB = new TripwireVault(IPayable(payable(proxy)), address(rc), owner, guardian, recovery);
        chainOf[address(vaultA)] = BASE;
        chainOf[address(vaultB)] = UNI;

        rc.addVault(BASE, address(vaultA));
        rc.addVault(UNI, address(vaultB));
        rc.setAssetWeight(BASE, address(0), 1e18);
        rc.setAssetWeight(UNI, address(0), 1e18);

        vm.deal(address(vaultA), 10 ether);
        vm.deal(address(vaultB), 10 ether);

        token = new TestToken();
        token.transfer(address(vaultA), 2000e18);
        // 1 tUSD = 0.001 "ETH units" of risk value
        rc.setAssetWeight(BASE, address(token), 1e15);

        vm.recordLogs();
    }

    // ---------------------------------------------------------------- harness

    /// Replays every vault log through react() (as the system contract), then delivers
    /// every requested callback through the proxy with the first argument overwritten,
    /// repeating until quiescent. Returns the number of callbacks delivered.
    function _relay() internal returns (uint256 delivered) {
        for (uint256 round = 0; round < 10; round++) {
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 i = 0; i < logs.length; i++) {
                uint256 cid = chainOf[logs[i].emitter];
                if (cid == 0) continue;
                IReactive.LogRecord memory rec;
                rec.chainId = cid;
                rec.contractAddress = logs[i].emitter;
                uint256 n = logs[i].topics.length;
                if (n > 0) rec.topic0 = uint256(logs[i].topics[0]);
                if (n > 1) rec.topic1 = uint256(logs[i].topics[1]);
                if (n > 2) rec.topic2 = uint256(logs[i].topics[2]);
                if (n > 3) rec.topic3 = uint256(logs[i].topics[3]);
                rec.data = logs[i].data;
                rec.opCode = n;
                if (!sys.isSubscribed(address(rc), cid, logs[i].emitter, rec.topic0)) continue;
                vm.prank(SYSTEM);
                rc.react(rec);
            }
            uint256 count = sys.callbackCount();
            if (count == 0) return delivered;
            for (uint256 j = 0; j < count; j++) {
                (ISystemContract.CallbackConfiguration_V_1_0 memory cfg, address sender) = sys.callbackAt(j);
                assertEq(cfg.chainId, chainOf[cfg.recipient], "callback routed to wrong chain");
                bytes memory payload = cfg.payload;
                // Reactive Network overwrites the first argument with the requesting contract
                assembly {
                    mstore(add(payload, 36), sender)
                }
                vm.prank(proxy);
                (bool ok,) = cfg.recipient.call{ gas: cfg.gasLimit }(payload);
                assertTrue(ok, "callback reverted");
                delivered++;
            }
            sys.clearCallbacks();
        }
        revert("relay did not quiesce");
    }

    // ------------------------------------------------------------ subscriptions

    function test_addVault_subscribesToAllThreeTopics() public view {
        assertTrue(sys.isSubscribed(address(rc), BASE, address(vaultA), uint256(TripwireVault.Panic.selector)));
        assertTrue(sys.isSubscribed(address(rc), BASE, address(vaultA), uint256(TripwireVault.Outflow.selector)));
        assertTrue(sys.isSubscribed(address(rc), BASE, address(vaultA), uint256(TripwireVault.Recovered.selector)));
        assertTrue(sys.isSubscribed(address(rc), UNI, address(vaultB), uint256(TripwireVault.Panic.selector)));
        assertEq(rc.vaultCount(), 2);
    }

    function test_addVault_onlyOwner() public {
        vm.prank(attacker);
        vm.expectRevert(TripwireReactive.NotOwner.selector);
        rc.addVault(BASE, attacker);
    }

    function test_addVault_rejectsDuplicate() public {
        vm.expectRevert(TripwireReactive.VaultExists.selector);
        rc.addVault(BASE, address(vaultA));
    }

    function test_react_onlySystem() public {
        IReactive.LogRecord memory rec;
        vm.prank(attacker);
        vm.expectRevert();
        rc.react(rec);
    }

    // ------------------------------------------------------------------- panic

    function test_panic_freezesEveryOtherChain() public {
        vm.prank(owner);
        vaultA.panic();
        assertTrue(vaultA.frozen(), "source frozen locally");
        assertFalse(vaultB.frozen());

        uint256 n = _relay();
        assertEq(n, 1, "one callback per other vault");
        assertTrue(vaultB.frozen(), "remote vault frozen by callback");
        assertEq(rc.panicsRelayed(), 1);
    }

    function test_panic_byGuardianAndRecovery() public {
        vm.prank(guardian);
        vaultB.panic();
        _relay();
        assertTrue(vaultA.frozen());

        vm.prank(recovery);
        vaultA.panic(); // idempotent while already frozen
        assertTrue(vaultA.frozen());
    }

    function test_panic_strangerReverts() public {
        vm.prank(attacker);
        vm.expectRevert(TripwireVault.Unauthorized.selector);
        vaultA.panic();
    }

    function test_frozenVault_blocksWithdrawals() public {
        vm.prank(owner);
        vaultA.panic();
        _relay();
        vm.startPrank(owner);
        vm.expectRevert(TripwireVault.IsFrozen.selector);
        vaultB.withdrawETH(payable(attacker), 1 ether);
        vm.expectRevert(TripwireVault.IsFrozen.selector);
        vaultA.withdrawToken(address(token), attacker, 1e18);
        vm.stopPrank();
    }

    function test_freezeCallback_rejectsDirectCall() public {
        vm.prank(attacker);
        vm.expectRevert();
        vaultB.freeze(address(rc), 1, BASE, address(vaultA), 0, uint64(block.timestamp), 0);
    }

    function test_freezeCallback_rejectsForeignReactive() public {
        vm.prank(proxy);
        vm.expectRevert();
        vaultB.freeze(attacker, 1, BASE, address(vaultA), 0, uint64(block.timestamp), 0);
    }

    function test_freezeEvent_carriesLatencyData() public {
        vm.warp(1_000);
        vm.prank(owner);
        uint256 id = vaultA.panic();

        // react() on Reactive Network builds the exact freeze payload for the other chain
        Vm.Log[] memory logs = vm.getRecordedLogs();
        IReactive.LogRecord memory rec;
        rec.chainId = BASE;
        rec.contractAddress = address(vaultA);
        rec.topic0 = uint256(logs[0].topics[0]);
        rec.topic1 = uint256(logs[0].topics[1]);
        rec.topic2 = uint256(logs[0].topics[2]);
        rec.data = logs[0].data;
        rec.opCode = 3;
        vm.prank(SYSTEM);
        rc.react(rec);
        assertEq(sys.callbackCount(), 1);
        (ISystemContract.CallbackConfiguration_V_1_0 memory cfg,) = sys.callbackAt(0);
        assertEq(cfg.chainId, UNI);
        assertEq(cfg.recipient, address(vaultB));
        assertEq(
            cfg.payload,
            abi.encodeWithSelector(
                TripwireVault.freeze.selector, address(0), id, BASE, address(vaultA), uint8(0), uint64(1_000), 0
            )
        );

        // delivered two seconds later: Frozen carries both timestamps for latency accounting
        vm.warp(1_002);
        vm.expectEmit(true, true, true, true, address(vaultB));
        emit TripwireVault.Frozen(id, BASE, address(vaultA), 0, 1_000, 1_002);
        vm.prank(proxy);
        vaultB.freeze(address(rc), id, BASE, address(vaultA), 0, 1_000, 0);
    }

    // ---------------------------------------------------------------- velocity

    function test_velocity_crossChainOutflowTripsAllVaults() public {
        vm.startPrank(owner);
        vaultA.withdrawETH(payable(owner), 0.6 ether);
        vm.stopPrank();
        _relay();
        assertFalse(vaultA.frozen(), "single 0.6 under limit");

        vm.prank(owner);
        vaultB.withdrawETH(payable(owner), 0.6 ether); // 1.2 total across chains > 1.0 limit
        uint256 n = _relay();
        assertEq(n, 2, "freeze sent to every vault incl. source");
        assertTrue(vaultA.frozen());
        assertTrue(vaultB.frozen());
        assertEq(rc.trips(), 1);
    }

    function test_velocity_windowRollsOver() public {
        vm.prank(owner);
        vaultA.withdrawETH(payable(owner), 0.6 ether);
        _relay();
        vm.warp(block.timestamp + 1 hours + 1);
        vm.prank(owner);
        vaultB.withdrawETH(payable(owner), 0.6 ether);
        _relay();
        assertFalse(vaultA.frozen());
        assertFalse(vaultB.frozen());
        assertEq(rc.windowSpent(), 0.6 ether);
    }

    function test_velocity_tokenWeighted() public {
        vm.prank(owner);
        vaultA.withdrawToken(address(token), owner, 900e18); // 0.9 value
        _relay();
        assertFalse(vaultA.frozen());
        vm.prank(owner);
        vaultA.withdrawToken(address(token), owner, 150e18); // +0.15 -> 1.05
        _relay();
        assertTrue(vaultA.frozen());
        assertTrue(vaultB.frozen());
    }

    function test_velocity_tripsOnlyOncePerWindow() public {
        rc.setLimit(0.5 ether, 1 hours);
        vm.prank(owner);
        vaultA.withdrawETH(payable(owner), 0.6 ether);
        assertEq(_relay(), 2);
        assertEq(rc.trips(), 1);
    }

    function test_velocity_unweightedAssetIgnored() public {
        TestToken other = new TestToken();
        other.transfer(address(vaultB), 10e18);
        vm.prank(owner);
        vaultB.withdrawToken(address(other), owner, 10e18);
        _relay();
        assertEq(rc.windowSpent(), 0);
    }

    // ---------------------------------------------------------------- recovery

    function test_recovery_rotatesOwnerEverywhere() public {
        vm.prank(guardian);
        vaultA.panic();
        _relay();
        assertTrue(vaultB.frozen());

        vm.prank(recovery);
        vaultB.recover(newOwner);
        assertFalse(vaultB.frozen());
        assertEq(vaultB.owner(), newOwner);

        _relay();
        assertFalse(vaultA.frozen(), "remote unfrozen");
        assertEq(vaultA.owner(), newOwner, "remote owner rotated");
        assertEq(vaultA.epoch(), 1);
        assertEq(vaultB.epoch(), 1);

        // old (compromised) key is dead on every chain
        vm.prank(owner);
        vm.expectRevert(TripwireVault.Unauthorized.selector);
        vaultA.withdrawETH(payable(owner), 1);

        vm.prank(newOwner);
        vaultA.withdrawETH(payable(newOwner), 1 ether);
        assertEq(newOwner.balance, 1 ether);
    }

    function test_recovery_onlyRecoveryKey() public {
        vm.prank(owner);
        vm.expectRevert(TripwireVault.Unauthorized.selector);
        vaultA.recover(attacker);
        vm.prank(guardian);
        vm.expectRevert(TripwireVault.Unauthorized.selector);
        vaultA.recover(attacker);
    }

    function test_recovery_resetsVelocityWindow() public {
        vm.prank(owner);
        vaultA.withdrawETH(payable(owner), 1.1 ether);
        _relay();
        assertTrue(vaultB.frozen());
        vm.prank(recovery);
        vaultA.recover(newOwner);
        _relay();
        assertEq(rc.windowSpent(), 0);
        assertFalse(vaultB.frozen());
    }

    function test_staleFreeze_ignoredAfterRecovery() public {
        // panic issued at epoch 0 is still in flight when recovery lands at epoch 1
        vm.prank(recovery);
        vaultB.recover(newOwner);
        vm.prank(proxy);
        vaultB.freeze(address(rc), 7, BASE, address(vaultA), 0, uint64(block.timestamp), 0);
        assertFalse(vaultB.frozen(), "stale panic must not re-freeze");
    }

    function test_staleRecovery_ignored() public {
        vm.prank(recovery);
        vaultB.recover(newOwner); // epoch 1
        vm.prank(recovery);
        vaultB.recover(recovery); // epoch 2
        vm.prank(proxy);
        vaultB.applyRecovery(address(rc), attacker, 1, BASE);
        assertEq(vaultB.owner(), recovery);
    }

    function test_applyRecovery_rejectsForeignReactive() public {
        vm.prank(proxy);
        vm.expectRevert();
        vaultB.applyRecovery(attacker, attacker, 99, BASE);
    }

    // ------------------------------------------------------------------ misc

    function test_react_ignoresUnregisteredEmitter() public {
        TripwireVault rogue = new TripwireVault(IPayable(payable(proxy)), address(rc), attacker, attacker, attacker);
        IReactive.LogRecord memory rec;
        rec.chainId = BASE;
        rec.contractAddress = address(rogue);
        rec.topic0 = uint256(TripwireVault.Panic.selector);
        rec.topic1 = 1;
        rec.data = abi.encode(uint8(0), uint64(1), uint256(0));
        rec.opCode = 3;
        vm.prank(SYSTEM);
        rc.react(rec);
        assertEq(sys.callbackCount(), 0);
    }

    function test_noCallbackLoop() public {
        vm.prank(owner);
        vaultA.panic();
        assertEq(_relay(), 1);
        assertEq(_relay(), 0);
    }

    function test_withdrawETH_emitsOutflow() public {
        vm.expectEmit(true, true, false, true, address(vaultA));
        emit TripwireVault.Outflow(address(0), owner, 1 ether);
        vm.prank(owner);
        vaultA.withdrawETH(payable(owner), 1 ether);
    }

    function testFuzz_strangerCannotMoveFunds(address who, uint96 amt) public {
        vm.assume(who != owner);
        vm.prank(who);
        vm.expectRevert(TripwireVault.Unauthorized.selector);
        vaultA.withdrawETH(payable(who), amt);
    }
}
