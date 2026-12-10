// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {toWormholeFormat} from "wormhole-solidity-sdk/Utils.sol";

import {IManagerBase} from "../src/interfaces/IManagerBase.sol";
import {IRateLimiter} from "../src/interfaces/IRateLimiter.sol";
import {NttManager} from "../src/NttManager/NttManager.sol";
import {NttManagerWethUnwrap} from "../src/NttManager/NttManagerWethUnwrap.sol";
import {NttRefund748} from "../src/NttManager/NttRefund748.sol";
import {Transceiver} from "../src/Transceiver/Transceiver.sol";
import {DummyTokenMintAndBurn} from "../src/mocks/DummyToken.sol";
import {TransceiverStructs} from "../src/libraries/TransceiverStructs.sol";
import {DummyTransceiver} from "./mocks/DummyTransceiver.sol";
import {MockWETH9} from "./mocks/MockWETH9.sol";

/// @dev Chain 1's transceiver. Keeps the NttManager message `transfer` asks it to send.
contract RecordingTransceiver is Transceiver {
    bytes public lastNttManagerMessage;

    constructor(
        address nttManager
    ) Transceiver(nttManager) {}

    function getTransceiverType() external pure override returns (string memory) {
        return "recording";
    }

    function _quoteDeliveryPrice(
        uint16,
        TransceiverStructs.TransceiverInstruction memory
    ) internal pure override returns (uint256) {
        return 0;
    }

    function _sendMessage(
        uint16,
        uint256,
        address,
        bytes32,
        bytes32,
        TransceiverStructs.TransceiverInstruction memory,
        bytes memory nttManagerMessage
    ) internal override {
        lastNttManagerMessage = nttManagerMessage;
    }
}

/// @notice Chain 1 locks and sends while chain 2 is paused. The transfer queues on chain 2.
///         The owner cancels it there, so nothing is minted and it cannot be delivered again,
///         then upgrades chain 1 and refunds the locked WCTC to the sender.
contract TestPausedInboundRefund is Test {
    uint16 constant CHAIN_1 = 1;
    uint16 constant CHAIN_2 = 2;
    uint64 constant RATE_LIMIT_DURATION = 1 days;
    /// @dev Inbound limit on chain 2: above the paused-inbound minimum (8 wei), below the transfer.
    uint256 constant CHAIN_2_INBOUND_LIMIT = 1 ether;
    /// @dev Largest outbound limit: uint64 max at the 8 trimmed decimals, scaled back to 18.
    uint256 constant OUTBOUND_LIMIT = uint256(type(uint64).max) * 1e10;
    address constant SENDER = 0x030f333Af6c3F8837f4Dd98515a98A63D38bebE3;
    uint256 constant AMOUNT = 4_254.55531754 ether;
    bytes32 constant MESSAGE_SEQUENCE_SLOT = bytes32(uint256(keccak256("ntt.messageSequence")) - 1);

    MockWETH9 weth;
    DummyTokenMintAndBurn minted;
    NttManagerWethUnwrap chain1;
    NttManager chain2;
    RecordingTransceiver chain1Transceiver;
    DummyTransceiver chain2Transceiver;

    function setUp() public {
        weth = new MockWETH9();
        minted = new DummyTokenMintAndBurn();

        NttManagerWethUnwrap chain1Implementation = new NttManagerWethUnwrap(
            address(weth), IManagerBase.Mode.LOCKING, CHAIN_1, RATE_LIMIT_DURATION, false
        );
        chain1 = NttManagerWethUnwrap(
            payable(address(new ERC1967Proxy(address(chain1Implementation), "")))
        );
        chain1.initialize();

        NttManager chain2Implementation = new NttManager(
            address(minted), IManagerBase.Mode.BURNING, CHAIN_2, RATE_LIMIT_DURATION, false
        );
        chain2 = NttManager(address(new ERC1967Proxy(address(chain2Implementation), "")));
        chain2.initialize();

        chain1Transceiver = new RecordingTransceiver(address(chain1));
        chain2Transceiver = new DummyTransceiver(address(chain2));
        chain1.setTransceiver(address(chain1Transceiver));
        chain2.setTransceiver(address(chain2Transceiver));

        chain1.setOutboundLimit(OUTBOUND_LIMIT);
        chain1.setPeer(CHAIN_2, toWormholeFormat(address(chain2)), 18, type(uint64).max);
        // Chain 2 accepts inbound while paused, but this transfer is over the limit, so it queues.
        chain2.setPeer(CHAIN_1, toWormholeFormat(address(chain1)), 18, CHAIN_2_INBOUND_LIMIT);

        // The next send is message 748, the transfer the refund function pays.
        vm.store(address(chain1), MESSAGE_SEQUENCE_SLOT, bytes32(uint256(748)));
    }

    function test_bridgeWhilePaused_cancelOnChain2_ownerRefundsOnChain1() public {
        chain2.pause();
        assertTrue(chain2.isPaused());

        vm.deal(SENDER, AMOUNT);
        vm.startPrank(SENDER);
        weth.deposit{value: AMOUNT}();
        weth.approve(address(chain1), AMOUNT);
        chain1.transfer(AMOUNT, CHAIN_2, toWormholeFormat(SENDER));
        vm.stopPrank();

        assertEq(weth.balanceOf(SENDER), 0, "sender locked the WCTC");
        assertEq(weth.balanceOf(address(chain1)), AMOUNT, "hub holds the locked WCTC");
        assertEq(chain1.getOutboundQueuedTransfer(748).txTimestamp, 0, "chain 1 sent, not queued");

        bytes memory sent = chain1Transceiver.lastNttManagerMessage();
        TransceiverStructs.NttManagerMessage memory message =
            TransceiverStructs.parseNttManagerMessage(sent);
        assertEq(uint256(message.id), 748);
        bytes32 digest = TransceiverStructs.nttManagerMessageDigest(CHAIN_1, message);

        (, bytes memory encoded) = TransceiverStructs.buildAndEncodeTransceiverMessage(
            0x99455454,
            toWormholeFormat(address(chain1)),
            toWormholeFormat(address(chain2)),
            sent,
            new bytes(0)
        );
        chain2Transceiver.receiveMessage(encoded);

        assertTrue(chain2.isPaused());
        assertEq(minted.balanceOf(SENDER), 0, "paused chain 2 minted nothing");
        assertEq(minted.totalSupply(), 0);
        assertGt(chain2.getInboundQueuedTransfer(digest).txTimestamp, 0, "inbound is queued");
        assertTrue(chain2.isMessageExecuted(digest));

        chain2.cancelInboundQueuedTransfer(digest);

        assertEq(chain2.getInboundQueuedTransfer(digest).txTimestamp, 0);
        assertTrue(chain2.isMessageExecuted(digest), "cancel leaves the message executed");
        assertEq(minted.balanceOf(SENDER), 0);
        assertEq(minted.totalSupply(), 0);

        chain2.unpause();
        vm.expectRevert(
            abi.encodeWithSelector(IRateLimiter.InboundQueuedTransferNotFound.selector, digest)
        );
        chain2.completeInboundQueuedTransfer(digest);

        DummyTransceiver another = new DummyTransceiver(address(chain2));
        chain2.setTransceiver(address(another));
        another.receiveMessage(encoded);
        assertEq(minted.balanceOf(SENDER), 0, "a later delivery does not mint");
        assertEq(minted.totalSupply(), 0);
        assertEq(chain2.getInboundQueuedTransfer(digest).txTimestamp, 0);

        NttRefund748 refundImplementation = new NttRefund748(
            address(weth), IManagerBase.Mode.LOCKING, CHAIN_1, RATE_LIMIT_DURATION, false
        );
        chain1.pause();
        chain1.upgrade(address(refundImplementation));
        NttRefund748(payable(address(chain1))).refundTransfer748();

        assertEq(weth.balanceOf(SENDER), AMOUNT, "owner refund returns the locked WCTC");
        assertEq(weth.balanceOf(address(chain1)), 0);
        assertEq(minted.balanceOf(SENDER), 0, "chain 2 still minted nothing");

        vm.expectRevert(NttRefund748.AlreadyRefunded.selector);
        NttRefund748(payable(address(chain1))).refundTransfer748();
    }
}
