// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IManagerBase} from "../src/interfaces/IManagerBase.sol";
import {IRateLimiter} from "../src/interfaces/IRateLimiter.sol";
import {IRateLimiterEvents} from "../src/interfaces/IRateLimiterEvents.sol";
import {DummyToken, DummyTokenDifferentDecimals} from "../src/mocks/DummyToken.sol";
import {OwnableUpgradeable} from "../src/libraries/external/OwnableUpgradeable.sol";
import {PausableUpgradeable} from "../src/libraries/PausableUpgradeable.sol";
import {TransceiverStructs} from "../src/libraries/TransceiverStructs.sol";
import {
    TrimmedAmount,
    TrimmedAmountLib,
    packTrimmedAmount
} from "../src/libraries/TrimmedAmount.sol";
import {DummyTransceiver} from "./mocks/DummyTransceiver.sol";
import {MockNttManagerContract} from "./mocks/MockNttManager.sol";
import {TransceiverHelpersLib} from "./libraries/TransceiverHelpers.sol";

/// @notice While paused, inbound transfers from a chain whose inbound limit is above 8 wei still
///         go through; the owner can cancel a queued inbound transfer.
contract TestNttManagerPausedInbound is Test, IRateLimiterEvents {
    using TrimmedAmountLib for TrimmedAmount;

    /// @dev Mirrors INttManager.InboundTransferCancelled: 0.8.19 cannot emit an interface event.
    event InboundTransferCancelled(bytes32 indexed digest, address recipient, uint256 amount);

    uint16 constant CHAIN_ID = 7;
    uint16 constant SOURCE = TransceiverHelpersLib.SENDING_CHAIN_ID;
    address constant RECIPIENT = address(0x456);

    MockNttManagerContract nttManager;
    DummyToken token;
    DummyTransceiver e1;
    DummyTransceiver e2;

    function setUp() public {
        _deploy(new DummyToken());
    }

    function _deploy(
        DummyToken token_
    ) internal {
        token = token_;
        MockNttManagerContract implementation = new MockNttManagerContract(
            address(token), IManagerBase.Mode.LOCKING, CHAIN_ID, 1 days, false
        );
        nttManager = MockNttManagerContract(address(new ERC1967Proxy(address(implementation), "")));
        nttManager.initialize();
        (e1, e2) = TransceiverHelpersLib.setup_transceivers(nttManager);
    }

    /// @dev Configures the source chain with `inboundLimit`, pauses if asked, and returns the
    ///      encoded transceiver message and its digest for a transfer of `amount` to RECIPIENT.
    function _prepare(
        TrimmedAmount amount,
        TrimmedAmount inboundLimit,
        bool paused
    ) internal returns (bytes memory encodedEm, bytes32 digest) {
        TransceiverStructs.NttManagerMessage memory m = TransceiverHelpersLib.buildNttManagerMessage(
            RECIPIENT, bytes32(0), CHAIN_ID, nttManager, amount
        );
        TransceiverHelpersLib.prepTokenReceive(nttManager, nttManager, amount, inboundLimit);
        (, encodedEm) = TransceiverStructs.buildAndEncodeTransceiverMessage(
            TransceiverHelpersLib.TEST_TRANSCEIVER_PAYLOAD_PREFIX,
            bytes32(uint256(uint160(address(nttManager)))),
            bytes32(uint256(uint160(address(nttManager)))),
            TransceiverStructs.encodeNttManagerMessage(m),
            new bytes(0)
        );
        digest = TransceiverStructs.nttManagerMessageDigest(SOURCE, m);
        if (paused) nttManager.pause();
    }

    function _deliver(
        bytes memory encodedEm
    ) internal {
        e1.receiveMessage(encodedEm);
        e2.receiveMessage(encodedEm);
    }

    // =============== Receiving while paused ===============

    function test_paused_inboundAboveMinLimitGoesThrough() public {
        TrimmedAmount amount = packTrimmedAmount(50, 8);
        (bytes memory encodedEm, bytes32 digest) = _prepare(amount, packTrimmedAmount(100, 8), true);

        _deliver(encodedEm);

        assertTrue(nttManager.isPaused());
        assertEq(token.balanceOf(RECIPIENT), amount.untrim(token.decimals()));
        assertTrue(nttManager.isMessageExecuted(digest));
    }

    function test_paused_inboundZeroLimitReverts() public {
        (bytes memory encodedEm,) =
            _prepare(packTrimmedAmount(50, 8), packTrimmedAmount(0, 8), true);

        vm.expectRevert(PausableUpgradeable.RequireContractIsNotPaused.selector);
        e1.receiveMessage(encodedEm);
    }

    function test_paused_inboundLimitOf8WeiReverts() public {
        _deploy(new DummyTokenDifferentDecimals(6));
        (bytes memory encodedEm,) = _prepare(packTrimmedAmount(5, 6), packTrimmedAmount(8, 6), true);

        vm.expectRevert(PausableUpgradeable.RequireContractIsNotPaused.selector);
        e1.receiveMessage(encodedEm);
    }

    function test_paused_inboundLimitOf9WeiGoesThrough() public {
        _deploy(new DummyTokenDifferentDecimals(6));
        (bytes memory encodedEm,) = _prepare(packTrimmedAmount(5, 6), packTrimmedAmount(9, 6), true);

        _deliver(encodedEm);

        assertEq(token.balanceOf(RECIPIENT), 5);
    }

    function test_paused_executeMsgUsesTheSameCheck() public {
        TransceiverStructs.NttManagerMessage memory m;
        nttManager.setInboundLimit(0, SOURCE);
        nttManager.pause();

        vm.expectRevert(PausableUpgradeable.RequireContractIsNotPaused.selector);
        nttManager.executeMsg(SOURCE, bytes32(0), m);
    }

    function test_paused_overLimitTransferIsQueuedAndCannotBeCompleted() public {
        (bytes memory encodedEm, bytes32 digest) =
            _prepare(packTrimmedAmount(50, 8), packTrimmedAmount(5, 8), true);

        e1.receiveMessage(encodedEm);
        vm.expectEmit(address(nttManager));
        emit InboundTransferQueued(digest);
        e2.receiveMessage(encodedEm);
        assertEq(token.balanceOf(RECIPIENT), 0);

        vm.warp(block.timestamp + nttManager.rateLimitDuration());
        vm.expectRevert(PausableUpgradeable.RequireContractIsNotPaused.selector);
        nttManager.completeInboundQueuedTransfer(digest);
    }

    // =============== Owner cancels a queued inbound transfer ===============

    function test_cancelInbound_removesTheEntryAndBlocksRedelivery() public {
        TrimmedAmount amount = packTrimmedAmount(50, 8);
        (bytes memory encodedEm, bytes32 digest) = _prepare(amount, packTrimmedAmount(5, 8), false);
        _deliver(encodedEm);
        assertGt(nttManager.getInboundQueuedTransfer(digest).txTimestamp, 0);

        vm.expectEmit(address(nttManager));
        emit InboundTransferCancelled(digest, RECIPIENT, amount.untrim(token.decimals()));
        nttManager.cancelInboundQueuedTransfer(digest);

        assertEq(nttManager.getInboundQueuedTransfer(digest).txTimestamp, 0);
        assertTrue(nttManager.isMessageExecuted(digest));

        vm.warp(block.timestamp + nttManager.rateLimitDuration());
        vm.expectRevert(
            abi.encodeWithSelector(IRateLimiter.InboundQueuedTransferNotFound.selector, digest)
        );
        nttManager.completeInboundQueuedTransfer(digest);

        // A third attestation of the same message neither queues nor pays it again.
        DummyTransceiver e3 = new DummyTransceiver(address(nttManager));
        nttManager.setTransceiver(address(e3));
        e3.receiveMessage(encodedEm);
        assertEq(nttManager.getInboundQueuedTransfer(digest).txTimestamp, 0);
        assertEq(token.balanceOf(RECIPIENT), 0);
    }

    function test_cancelInbound_worksWhilePaused() public {
        (bytes memory encodedEm, bytes32 digest) =
            _prepare(packTrimmedAmount(50, 8), packTrimmedAmount(5, 8), false);
        _deliver(encodedEm);
        nttManager.pause();

        nttManager.cancelInboundQueuedTransfer(digest);

        assertEq(nttManager.getInboundQueuedTransfer(digest).txTimestamp, 0);
    }

    function test_cancelInbound_onlyOwner() public {
        (bytes memory encodedEm, bytes32 digest) =
            _prepare(packTrimmedAmount(50, 8), packTrimmedAmount(5, 8), false);
        _deliver(encodedEm);

        address notOwner = address(0xBEEF);
        vm.expectRevert(
            abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, notOwner)
        );
        vm.prank(notOwner);
        nttManager.cancelInboundQueuedTransfer(digest);
    }

    function test_cancelInbound_revertsWhenNotQueued() public {
        bytes32 digest = keccak256("missing");
        vm.expectRevert(
            abi.encodeWithSelector(IRateLimiter.InboundQueuedTransferNotFound.selector, digest)
        );
        nttManager.cancelInboundQueuedTransfer(digest);
    }
}
