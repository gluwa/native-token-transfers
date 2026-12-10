// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

import {Test, stdError} from "forge-std/Test.sol";

import {IManagerBase} from "../src/interfaces/IManagerBase.sol";
import {INttManager} from "../src/interfaces/INttManager.sol";
import {IRateLimiter} from "../src/interfaces/IRateLimiter.sol";
import {PausableUpgradeable} from "../src/libraries/PausableUpgradeable.sol";
import {OwnableUpgradeable} from "../src/libraries/external/OwnableUpgradeable.sol";
import {NttManagerWethUnwrap} from "../src/NttManager/NttManagerWethUnwrap.sol";
import {NttQueueRescue} from "../src/NttManager/NttQueueRescue.sol";
import {DummyTransceiver} from "./mocks/DummyTransceiver.sol";
import {MockWETH9} from "./mocks/MockWETH9.sol";

import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {toWormholeFormat} from "wormhole-solidity-sdk/Utils.sol";

/// @notice Unit tests for NttQueueRescue on a local copy of the WCTC hub setup: a LOCKING
///         NttManagerWethUnwrap behind a proxy, an outbound limit of 0 so that transfers queue,
///         a Safe-like owner and a separate pauser. The batch tests make the same calls, in the
///         same order, as the Safe batch. NttQueueRescueFork.t.sol runs the real batch on a fork.
contract TestNttQueueRescue is Test {
    event QueuedTransferRescued(
        uint64 indexed sequence, address indexed sender, address recipient, uint256 amount
    );
    event Upgraded(address indexed implementation);

    bytes32 constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    uint16 constant CHAIN_ID = 59;
    uint16 constant PEER_CHAIN_ID = 2;
    uint64 constant RATE_LIMIT_DURATION = 1 days;

    MockWETH9 weth;
    NttManagerWethUnwrap liveImplementation;
    NttQueueRescue rescueImplementation;
    NttManagerWethUnwrap hub;

    address safe = makeAddr("safe");
    address pauser = makeAddr("pauser");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address recipient = makeAddr("recipient");

    /// Like 749: stays queued.
    uint64 keptSequence;
    /// Like 750, 751 and 752: rescued.
    uint64[3] rescueSequences;
    uint256[3] rescueAmounts = [uint256(88.66 ether), 79.56 ether, 11.42161399 ether];
    address[3] rescueSenders;

    function setUp() public {
        weth = new MockWETH9();
        liveImplementation = new NttManagerWethUnwrap(
            address(weth), IManagerBase.Mode.LOCKING, CHAIN_ID, RATE_LIMIT_DURATION, false
        );
        rescueImplementation = new NttQueueRescue(
            address(weth), IManagerBase.Mode.LOCKING, CHAIN_ID, RATE_LIMIT_DURATION, false
        );

        hub = NttManagerWethUnwrap(
            payable(address(new ERC1967Proxy(address(liveImplementation), "")))
        );
        hub.initialize();
        hub.setTransceiver(address(new DummyTransceiver(address(hub))));
        hub.setPeer(PEER_CHAIN_ID, toWormholeFormat(makeAddr("peer")), 18, type(uint64).max);
        hub.setOutboundLimit(0);
        hub.transferPauserCapability(pauser);
        hub.transferOwnership(safe);

        keptSequence = _queue(alice, 7.87 ether);
        rescueSenders = [alice, alice, bob];
        for (uint256 i = 0; i < 3; i++) {
            rescueSequences[i] = _queue(rescueSenders[i], rescueAmounts[i]);
        }
    }

    // ==================== The rescue =============================================================

    function test_rescue_paysTheRecipientInWctcAndDeletesTheEntry() public {
        _pause();
        _upgrade(address(rescueImplementation));
        uint256 hubBalance = weth.balanceOf(address(hub));
        bytes memory kept = abi.encode(hub.getOutboundQueuedTransfer(keptSequence));

        vm.expectEmit(true, true, true, true, address(hub));
        emit QueuedTransferRescued(rescueSequences[0], alice, recipient, rescueAmounts[0]);
        _rescue(rescueSequences[0], recipient);

        assertEq(weth.balanceOf(recipient), rescueAmounts[0], "recipient WCTC");
        assertEq(recipient.balance, 0, "paid in WCTC, not unwrapped");
        assertEq(weth.balanceOf(address(hub)), hubBalance - rescueAmounts[0], "hub WCTC");
        _assertDeleted(rescueSequences[0]);
        assertEq(abi.encode(hub.getOutboundQueuedTransfer(keptSequence)), kept, "other entry");
        assertEq(
            hub.getOutboundQueuedTransfer(rescueSequences[1]).txTimestamp,
            block.timestamp,
            "next entry still queued"
        );
    }

    function test_batch_rescuesAllThreeAndSwitchesBack() public {
        _pause();
        uint256 hubBalance = weth.balanceOf(address(hub));
        bytes memory kept = abi.encode(hub.getOutboundQueuedTransfer(keptSequence));
        bytes memory outboundLimit = abi.encode(hub.getOutboundLimitParams());
        uint64 nextSequence = hub.nextMessageSequence();

        // The same calls as the Safe batch, in the same order.
        vm.expectEmit(true, true, true, true, address(hub));
        emit Upgraded(address(rescueImplementation));
        _upgrade(address(rescueImplementation));
        uint256 total;
        for (uint256 i = 0; i < 3; i++) {
            vm.expectEmit(true, true, true, true, address(hub));
            emit QueuedTransferRescued(
                rescueSequences[i], rescueSenders[i], recipient, rescueAmounts[i]
            );
            _rescue(rescueSequences[i], recipient);
            total += rescueAmounts[i];
        }
        vm.expectEmit(true, true, true, true, address(hub));
        emit Upgraded(address(liveImplementation));
        _upgrade(address(liveImplementation));

        assertEq(_implementation(), address(liveImplementation), "switched back");
        assertEq(weth.balanceOf(recipient), total, "recipient WCTC");
        assertEq(weth.balanceOf(address(hub)), hubBalance - total, "hub WCTC");
        for (uint256 i = 0; i < 3; i++) {
            _assertDeleted(rescueSequences[i]);
        }
        assertEq(abi.encode(hub.getOutboundQueuedTransfer(keptSequence)), kept, "other entry");
        assertTrue(hub.isPaused(), "still paused");
        assertEq(hub.owner(), safe, "owner");
        assertEq(hub.pauser(), pauser, "pauser");
        assertEq(hub.nextMessageSequence(), nextSequence, "next sequence");
        assertEq(abi.encode(hub.getOutboundLimitParams()), outboundLimit, "outbound limit");

        // The rescue function is gone with the switch back.
        vm.prank(safe);
        vm.expectRevert();
        NttQueueRescue(payable(address(hub))).rescueQueuedTransfer(keptSequence, recipient);
    }

    function test_rescuedTransfers_cannotBeCompletedOrCancelledAfterUnpause() public {
        _pause();
        _upgrade(address(rescueImplementation));
        for (uint256 i = 0; i < 3; i++) {
            _rescue(rescueSequences[i], recipient);
        }
        _upgrade(address(liveImplementation));
        vm.prank(safe);
        hub.unpause();
        vm.warp(block.timestamp + RATE_LIMIT_DURATION + 1);

        for (uint256 i = 0; i < 3; i++) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    IRateLimiter.OutboundQueuedTransferNotFound.selector, rescueSequences[i]
                )
            );
            hub.completeOutboundQueuedTransfer(rescueSequences[i]);

            vm.prank(rescueSenders[i]);
            vm.expectRevert(
                abi.encodeWithSelector(
                    IRateLimiter.OutboundQueuedTransferNotFound.selector, rescueSequences[i]
                )
            );
            hub.cancelOutboundQueuedTransfer(rescueSequences[i]);
        }

        // The transfer that wasn't rescued can still be cancelled, and pays out native coin.
        uint256 aliceBalance = alice.balance;
        vm.prank(alice);
        hub.cancelOutboundQueuedTransfer(keptSequence);
        assertEq(alice.balance - aliceBalance, 7.87 ether, "cancel refunds native coin");
        _assertDeleted(keptSequence);
    }

    // ==================== Who, when and what =====================================================

    function test_rescue_onlyOwner() public {
        _pause();
        _upgrade(address(rescueImplementation));

        address[3] memory callers = [alice, pauser, address(this)];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert(
                abi.encodeWithSelector(
                    OwnableUpgradeable.OwnableUnauthorizedAccount.selector, callers[i]
                )
            );
            NttQueueRescue(payable(address(hub)))
                .rescueQueuedTransfer(rescueSequences[0], callers[i]);
        }
        _assertQueued(rescueSequences[0]);
    }

    function test_rescue_onlyWhilePaused() public {
        _upgrade(address(rescueImplementation));

        vm.prank(safe);
        vm.expectRevert(PausableUpgradeable.RequireContractIsPaused.selector);
        NttQueueRescue(payable(address(hub))).rescueQueuedTransfer(rescueSequences[0], recipient);
        _assertQueued(rescueSequences[0]);
    }

    function test_rescue_rejectsTheZeroAddress() public {
        _pause();
        _upgrade(address(rescueImplementation));
        uint256 hubBalance = weth.balanceOf(address(hub));

        vm.prank(safe);
        vm.expectRevert(INttManager.InvalidRecipient.selector);
        NttQueueRescue(payable(address(hub))).rescueQueuedTransfer(rescueSequences[0], address(0));

        _assertQueued(rescueSequences[0]);
        assertEq(weth.balanceOf(address(hub)), hubBalance, "hub WCTC");
    }

    function test_rescue_rejectsUnknownAndRescuedSequences() public {
        _pause();
        _upgrade(address(rescueImplementation));

        uint64 unknown = hub.nextMessageSequence();
        vm.prank(safe);
        vm.expectRevert(
            abi.encodeWithSelector(IRateLimiter.OutboundQueuedTransferNotFound.selector, unknown)
        );
        NttQueueRescue(payable(address(hub))).rescueQueuedTransfer(unknown, recipient);

        _rescue(rescueSequences[0], recipient);
        vm.prank(safe);
        vm.expectRevert(
            abi.encodeWithSelector(
                IRateLimiter.OutboundQueuedTransferNotFound.selector, rescueSequences[0]
            )
        );
        NttQueueRescue(payable(address(hub))).rescueQueuedTransfer(rescueSequences[0], recipient);
        assertEq(weth.balanceOf(recipient), rescueAmounts[0], "paid once");
    }

    function test_rescue_notCallableOnTheImplementationItself() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                OwnableUpgradeable.OwnableUnauthorizedAccount.selector, address(this)
            )
        );
        rescueImplementation.rescueQueuedTransfer(rescueSequences[0], recipient);
    }

    function testFuzz_rescue_paysTheQueuedAmount(
        uint64 trimmedAmount
    ) public {
        // Amounts are trimmed to 8 decimals, so 18-decimal amounts are multiples of 1e10.
        uint256 amount = uint256(bound(trimmedAmount, 1, type(uint64).max)) * 1e10;
        uint64 sequence = _queue(bob, amount);
        _pause();
        _upgrade(address(rescueImplementation));

        vm.expectEmit(true, true, true, true, address(hub));
        emit QueuedTransferRescued(sequence, bob, recipient, amount);
        _rescue(sequence, recipient);

        assertEq(weth.balanceOf(recipient), amount);
        _assertDeleted(sequence);
    }

    // ==================== Construction and upgrade checks ========================================

    function test_constructor_rejectsBurningMode() public {
        vm.expectRevert(abi.encodeWithSelector(INttManager.InvalidMode.selector, uint8(1)));
        new NttQueueRescue(
            address(weth), IManagerBase.Mode.BURNING, CHAIN_ID, RATE_LIMIT_DURATION, false
        );
    }

    function test_upgrade_rejectsDifferentImmutables() public {
        NttQueueRescue[3] memory wrong = [
            new NttQueueRescue(
                address(new MockWETH9()),
                IManagerBase.Mode.LOCKING,
                CHAIN_ID,
                RATE_LIMIT_DURATION,
                false
            ),
            new NttQueueRescue(
                address(weth), IManagerBase.Mode.LOCKING, CHAIN_ID + 1, RATE_LIMIT_DURATION, false
            ),
            new NttQueueRescue(address(weth), IManagerBase.Mode.LOCKING, CHAIN_ID, 2 days, false)
        ];
        for (uint256 i = 0; i < wrong.length; i++) {
            vm.prank(safe);
            vm.expectRevert(stdError.assertionError);
            hub.upgrade(address(wrong[i]));
        }
        assertEq(_implementation(), address(liveImplementation));
    }

    // ==================== Helpers ================================================================

    function _queue(
        address sender,
        uint256 amount
    ) internal returns (uint64 sequence) {
        vm.deal(sender, sender.balance + amount);
        vm.startPrank(sender);
        weth.deposit{value: amount}();
        weth.approve(address(hub), amount);
        sequence = hub.transfer(
            amount,
            PEER_CHAIN_ID,
            toWormholeFormat(sender),
            toWormholeFormat(sender),
            true,
            new bytes(1)
        );
        vm.stopPrank();
        _assertQueued(sequence);
    }

    function _pause() internal {
        vm.prank(pauser);
        hub.pause();
    }

    function _upgrade(
        address implementation
    ) internal {
        vm.prank(safe);
        hub.upgrade(implementation);
    }

    function _rescue(
        uint64 sequence,
        address to
    ) internal {
        vm.prank(safe);
        NttQueueRescue(payable(address(hub))).rescueQueuedTransfer(sequence, to);
    }

    function _implementation() internal view returns (address) {
        return address(uint160(uint256(vm.load(address(hub), IMPLEMENTATION_SLOT))));
    }

    function _assertQueued(
        uint64 sequence
    ) internal {
        assertGt(hub.getOutboundQueuedTransfer(sequence).txTimestamp, 0, "queued");
    }

    function _assertDeleted(
        uint64 sequence
    ) internal {
        IRateLimiter.OutboundQueuedTransfer memory empty;
        assertEq(abi.encode(hub.getOutboundQueuedTransfer(sequence)), abi.encode(empty), "deleted");
    }
}
