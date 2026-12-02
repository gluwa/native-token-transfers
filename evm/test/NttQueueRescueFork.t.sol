// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

import {Test, Vm} from "forge-std/Test.sol";

import {IManagerBase} from "../src/interfaces/IManagerBase.sol";
import {IRateLimiter} from "../src/interfaces/IRateLimiter.sol";
import {IWETH} from "../src/interfaces/IWETH.sol";
import {NttManagerWethUnwrap} from "../src/NttManager/NttManagerWethUnwrap.sol";
import {NttQueueRescue} from "../src/NttManager/NttQueueRescue.sol";
import {ISafe, NttQueueRescueBatch as Batch} from "../script/helpers/NttQueueRescueBatch.sol";

import {toWormholeFormat} from "wormhole-solidity-sdk/Utils.sol";

/// @notice Rehearses the SMC-1951 rescue on a fork of Creditcoin. Three Safe owners approve the
///         batch transaction that NttQueueRescueSafeTx.s.sol prints, and `execTransaction` runs
///         it with a DELEGATECALL to MultiSendCallOnly. The tests then check the plan's pass
///         criteria, and that the hub works as before once it is unpaused.
///
///         Skipped unless CREDITCOIN_RPC_URL is set. Use the `rescue` profile, which builds
///         NttQueueRescue as it will be deployed and links the live TransceiverStructs library:
///
///         cd evm
///         CREDITCOIN_RPC_URL=https://mainnet3.creditcoin.network FOUNDRY_PROFILE=rescue \
///             forge test --match-path test/NttQueueRescueFork.t.sol -vvv
///
///         Optional:
///         - CREDITCOIN_FORK_BLOCK: the block to fork at, 0 for the latest. Defaults to
///           DEFAULT_FORK_BLOCK, which needs an RPC that serves historical state.
///         - NTT_QUEUE_RESCUE: a deployed NttQueueRescue to use instead of a new one, with
///           NTT_QUEUE_RESCUE_CODEHASH, its recorded runtime code hash.
///         - RESCUE_RECIPIENT: who receives the WCTC. Defaults to the Safe.
contract NttQueueRescueForkTest is Test {
    /// @dev 18:42 UTC on 2026-12-02. The hub is paused, 750 to 752 are queued, Safe nonce 177.
    uint256 constant DEFAULT_FORK_BLOCK = 4_750_147;

    bytes32 constant INITIALIZABLE_SLOT =
        0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00;

    bytes32 constant UPGRADED = keccak256("Upgraded(address)");
    bytes32 constant INITIALIZED = keccak256("Initialized(uint64)");
    bytes32 constant RESCUED = keccak256("QueuedTransferRescued(uint64,address,address,uint256)");
    bytes32 constant TRANSFER = keccak256("Transfer(address,address,uint256)");
    bytes32 constant EXECUTION_SUCCESS = keccak256("ExecutionSuccess(bytes32,uint256)");

    /// @dev Wormhole chain ID of Ethereum, where every queued transfer goes.
    uint16 constant ETHEREUM = 2;
    /// @dev Wormhole chain ID of BSC, the hub's other peer.
    uint16 constant BSC = 4;
    /// @dev Queued transfers that stay in the queue.
    uint64 constant KEPT_736 = 736;
    uint64 constant KEPT_749 = 749;

    NttManagerWethUnwrap hub = NttManagerWethUnwrap(payable(Batch.HUB));
    IWETH wctc = IWETH(Batch.WCTC);
    ISafe safe = ISafe(Batch.SAFE);

    address rescueImplementation;
    address recipient;

    struct HubState {
        address implementation;
        bool paused;
        address owner;
        address pauser;
        uint64 nextSequence;
        uint8 threshold;
        address[] transceivers;
        bytes outboundLimit;
        bytes peers;
        bytes inboundLimits;
        bytes keptTransfers;
    }

    function setUp() public {
        string memory rpc = vm.envOr("CREDITCOIN_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        uint256 forkBlock = vm.envOr("CREDITCOIN_FORK_BLOCK", DEFAULT_FORK_BLOCK);
        if (forkBlock == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, forkBlock);

        Batch.checkHub();

        rescueImplementation = vm.envOr("NTT_QUEUE_RESCUE", address(0));
        bytes32 expectedCodeHash;
        if (rescueImplementation == address(0)) {
            rescueImplementation = address(
                new NttQueueRescue(
                    Batch.WCTC,
                    IManagerBase.Mode.LOCKING,
                    Batch.WORMHOLE_CHAIN_ID,
                    Batch.RATE_LIMIT_DURATION,
                    false
                )
            );
            expectedCodeHash = rescueImplementation.codehash;
        } else {
            expectedCodeHash = vm.envBytes32("NTT_QUEUE_RESCUE_CODEHASH");
        }
        // The size check fails unless NttQueueRescue was built with the `rescue` profile.
        Batch.checkSize(rescueImplementation);
        Batch.checkRescueImplementation(rescueImplementation, expectedCodeHash);

        recipient = vm.envOr("RESCUE_RECIPIENT", Batch.SAFE);
        Batch.checkRecipient(recipient, rescueImplementation);
    }

    // ==================== The batch ==============================================================

    function test_safeBatch_rescuesTheThreeTransfers() public {
        HubState memory before = _hubState();
        uint256 hubBalance = wctc.balanceOf(Batch.HUB);
        uint256 recipientBalance = wctc.balanceOf(recipient);
        uint256 nonce = safe.nonce();
        uint64 initializedVersion = _initializedVersion();

        bytes memory data = Batch.safeTransactionData(rescueImplementation, recipient);
        bytes memory signatures = _approve(data);
        vm.recordLogs();
        uint256 gasUsed = _execTransaction(data, signatures);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        emit log_named_uint("execTransaction gas", gasUsed);
        assertLt(gasUsed, block.gaslimit / 2, "fits easily in a block");

        assertEq(
            hubBalance - wctc.balanceOf(Batch.HUB), Batch.TOTAL_AMOUNT, "hub WCTC fell by the total"
        );
        assertEq(
            wctc.balanceOf(recipient) - recipientBalance,
            Batch.TOTAL_AMOUNT,
            "recipient WCTC rose by the total"
        );

        Batch.QueuedTransferToRescue[3] memory list = Batch.transfersToRescue();
        for (uint256 i = 0; i < list.length; i++) {
            _assertDeleted(list[i].sequence);
        }

        HubState memory afterwards = _hubState();
        assertEq(afterwards.implementation, Batch.LIVE_IMPLEMENTATION, "back on 0xD6Fe");
        assertTrue(afterwards.paused, "still paused");
        assertEq(afterwards.owner, Batch.SAFE, "owner is the Safe");
        _assertSameState(afterwards, before);

        assertEq(safe.nonce(), nonce + 1, "Safe nonce");
        assertEq(_initializedVersion(), initializedVersion + 2, "two migrations");

        // The switch back removed the rescue function.
        vm.prank(Batch.SAFE);
        (bool success,) = Batch.HUB
            .call(abi.encodeCall(NttQueueRescue.rescueQueuedTransfer, (KEPT_749, recipient)));
        assertFalse(success, "rescueQueuedTransfer is gone");

        _assertBatchLogs(logs, initializedVersion);
    }

    function test_safeBatch_isAllOrNothing() public {
        // Replace the last rescue with a sequence that isn't queued. That call reverts, so the
        // Safe reverts the whole transaction.
        bytes[] memory calls = Batch.hubCalls(rescueImplementation, recipient);
        calls[3] = abi.encodeCall(
            NttQueueRescue.rescueQueuedTransfer, (hub.nextMessageSequence(), recipient)
        );
        bytes memory data = Batch.safeTransactionData(calls);

        HubState memory before = _hubState();
        uint256 hubBalance = wctc.balanceOf(Batch.HUB);
        uint256 nonce = safe.nonce();
        bytes memory signatures = _approve(data);

        address executor = _sortedOwners()[0];
        vm.prank(executor, executor);
        vm.expectRevert(bytes("GS013"));
        safe.execTransaction(
            Batch.MULTI_SEND_CALL_ONLY,
            0,
            data,
            Batch.DELEGATECALL,
            0,
            0,
            0,
            address(0),
            payable(address(0)),
            signatures
        );

        _assertSameState(_hubState(), before);
        assertEq(Batch.hubImplementation(), Batch.LIVE_IMPLEMENTATION, "still on 0xD6Fe");
        assertEq(wctc.balanceOf(Batch.HUB), hubBalance, "hub WCTC");
        assertEq(safe.nonce(), nonce, "Safe nonce");
        Batch.checkHub();
    }

    // ==================== After unpausing ========================================================

    function test_afterUnpause_rescuedTransfersAreGoneAndTheHubWorksAsBefore() public {
        bytes memory data = Batch.safeTransactionData(rescueImplementation, recipient);
        _execTransaction(data, _approve(data));

        vm.prank(Batch.SAFE);
        hub.unpause();
        // A day later, anyone could complete any of the queued transfers that still exist.
        vm.warp(block.timestamp + 1 days);

        Batch.QueuedTransferToRescue[3] memory list = Batch.transfersToRescue();
        for (uint256 i = 0; i < list.length; i++) {
            bytes memory notFound = abi.encodeWithSelector(
                IRateLimiter.OutboundQueuedTransferNotFound.selector, list[i].sequence
            );
            vm.expectRevert(notFound);
            hub.completeOutboundQueuedTransfer(list[i].sequence);

            vm.prank(list[i].sender);
            vm.expectRevert(notFound);
            hub.cancelOutboundQueuedTransfer(list[i].sequence);
        }

        // 749: its sender can still cancel it and gets the CTC back.
        uint256 senderBalance = Batch.SENDER_8E4A.balance;
        uint256 hubBalance = wctc.balanceOf(Batch.HUB);
        vm.prank(Batch.SENDER_8E4A);
        hub.cancelOutboundQueuedTransfer(KEPT_749);
        assertEq(Batch.SENDER_8E4A.balance - senderBalance, 7_870 ether, "749 refunded in CTC");
        assertEq(hubBalance - wctc.balanceOf(Batch.HUB), 7_870 ether, "749 unlocked");
        _assertDeleted(KEPT_749);

        // 736: anyone can still complete it, which sends it to Ethereum.
        bytes memory instructions = hub.getOutboundQueuedTransfer(KEPT_736).transceiverInstructions;
        (, uint256 price) = hub.quoteDeliveryPrice(ETHEREUM, instructions);
        address anyone = makeAddr("anyone");
        vm.deal(anyone, price);
        vm.prank(anyone);
        hub.completeOutboundQueuedTransfer{value: price}(KEPT_736);
        _assertDeleted(KEPT_736);

        // A new transfer still goes into the queue, because the outbound limit is still 0.
        address user = makeAddr("bridge user");
        vm.deal(user, 100 ether);
        vm.startPrank(user);
        wctc.deposit{value: 100 ether}();
        wctc.approve(Batch.HUB, 100 ether);
        uint64 sequence = hub.transfer(
            100 ether, ETHEREUM, toWormholeFormat(user), toWormholeFormat(user), true, instructions
        );
        vm.stopPrank();
        assertEq(sequence, 753, "next sequence");
        assertEq(hub.getOutboundQueuedTransfer(sequence).sender, user, "queued");
    }

    // ==================== Helpers ================================================================

    /// @dev Has `threshold` owners approve the Safe transaction on chain, the way `approveHash`
    ///      does it, and returns the matching signatures: r = owner, s = 0, v = 1, sorted by
    ///      owner as the Safe requires.
    function _approve(
        bytes memory data
    ) internal returns (bytes memory signatures) {
        bytes32 txHash = Batch.safeTransactionHash(data, safe.nonce());
        address[] memory owners = _sortedOwners();
        for (uint256 i = 0; i < safe.getThreshold(); i++) {
            vm.prank(owners[i]);
            safe.approveHash(txHash);
            signatures =
                abi.encodePacked(signatures, uint256(uint160(owners[i])), uint256(0), uint8(1));
        }
    }

    /// @dev Runs the Safe transaction from the first owner, as the last signer would in the Safe
    ///      app, and returns the gas it used.
    function _execTransaction(
        bytes memory data,
        bytes memory signatures
    ) internal returns (uint256 gasUsed) {
        address executor = _sortedOwners()[0];
        vm.prank(executor, executor);
        gasUsed = gasleft();
        bool success = safe.execTransaction(
            Batch.MULTI_SEND_CALL_ONLY,
            0,
            data,
            Batch.DELEGATECALL,
            0,
            0,
            0,
            address(0),
            payable(address(0)),
            signatures
        );
        gasUsed -= gasleft();
        assertTrue(success, "execTransaction");
    }

    function _sortedOwners() internal view returns (address[] memory owners) {
        owners = safe.getOwners();
        for (uint256 i = 1; i < owners.length; i++) {
            address owner = owners[i];
            uint256 j = i;
            while (j > 0 && owners[j - 1] > owner) {
                owners[j] = owners[j - 1];
                j--;
            }
            owners[j] = owner;
        }
    }

    function _hubState() internal view returns (HubState memory state) {
        state.implementation = Batch.hubImplementation();
        state.paused = hub.isPaused();
        state.owner = hub.owner();
        state.pauser = hub.pauser();
        state.nextSequence = hub.nextMessageSequence();
        state.threshold = hub.getThreshold();
        state.transceivers = hub.getTransceivers();
        state.outboundLimit = abi.encode(hub.getOutboundLimitParams());
        state.peers = abi.encode(hub.getPeer(ETHEREUM), hub.getPeer(BSC));
        state.inboundLimits =
            abi.encode(hub.getInboundLimitParams(ETHEREUM), hub.getInboundLimitParams(BSC));
        state.keptTransfers = abi.encode(
            hub.getOutboundQueuedTransfer(KEPT_736), hub.getOutboundQueuedTransfer(KEPT_749)
        );
    }

    /// @dev Everything the batch must not change.
    function _assertSameState(
        HubState memory actual,
        HubState memory expected
    ) internal {
        assertEq(actual.implementation, expected.implementation, "implementation");
        assertEq(actual.paused, expected.paused, "paused");
        assertEq(actual.owner, expected.owner, "owner");
        assertEq(actual.pauser, expected.pauser, "pauser");
        assertEq(actual.nextSequence, expected.nextSequence, "next sequence");
        assertEq(actual.threshold, expected.threshold, "threshold");
        assertEq(actual.transceivers, expected.transceivers, "transceivers");
        assertEq(actual.outboundLimit, expected.outboundLimit, "outbound limit");
        assertEq(actual.peers, expected.peers, "peers");
        assertEq(actual.inboundLimits, expected.inboundLimits, "inbound limits");
        assertEq(actual.keptTransfers, expected.keptTransfers, "736 and 749");
    }

    /// @dev The hub emits exactly Upgraded and Initialized for each upgrade and one
    ///      QueuedTransferRescued per transfer, in batch order. WCTC moves only in the three
    ///      payouts. The Safe reports success.
    function _assertBatchLogs(
        Vm.Log[] memory logs,
        uint64 initializedVersion
    ) internal {
        Batch.QueuedTransferToRescue[3] memory list = Batch.transfersToRescue();
        bytes32[7] memory hubEvents =
            [UPGRADED, INITIALIZED, RESCUED, RESCUED, RESCUED, UPGRADED, INITIALIZED];
        uint256 hubCount;
        uint256 transferCount;
        bool executed;

        for (uint256 i = 0; i < logs.length; i++) {
            Vm.Log memory log = logs[i];
            if (log.emitter == Batch.HUB) {
                assertLt(hubCount, hubEvents.length, "extra hub event");
                assertEq(log.topics[0], hubEvents[hubCount], "hub event order");
                if (hubCount == 0) {
                    assertEq(log.topics[1], _word(rescueImplementation), "into NttQueueRescue");
                } else if (hubCount == 5) {
                    assertEq(log.topics[1], _word(Batch.LIVE_IMPLEMENTATION), "back to 0xD6Fe");
                } else if (hubCount == 1 || hubCount == 6) {
                    uint64 version = initializedVersion + (hubCount == 1 ? 1 : 2);
                    assertEq(log.data, abi.encode(version), "initializer version");
                } else {
                    Batch.QueuedTransferToRescue memory rescued = list[hubCount - 2];
                    assertEq(log.topics[1], bytes32(uint256(rescued.sequence)), "sequence");
                    assertEq(log.topics[2], _word(rescued.sender), "sender");
                    assertEq(log.data, abi.encode(recipient, rescued.amount), "recipient, amount");
                }
                hubCount++;
            } else if (log.emitter == Batch.WCTC) {
                assertLt(transferCount, list.length, "extra WCTC event");
                assertEq(log.topics[0], TRANSFER, "WCTC Transfer");
                assertEq(log.topics[1], _word(Batch.HUB), "from the hub");
                assertEq(log.topics[2], _word(recipient), "to the recipient");
                assertEq(log.data, abi.encode(list[transferCount].amount), "amount");
                transferCount++;
            } else if (log.emitter == Batch.SAFE && log.topics[0] == EXECUTION_SUCCESS) {
                executed = true;
            }
        }
        assertEq(hubCount, hubEvents.length, "hub events");
        assertEq(transferCount, list.length, "WCTC transfers");
        assertTrue(executed, "ExecutionSuccess");
    }

    function _assertDeleted(
        uint64 sequence
    ) internal {
        IRateLimiter.OutboundQueuedTransfer memory empty;
        assertEq(abi.encode(hub.getOutboundQueuedTransfer(sequence)), abi.encode(empty), "deleted");
    }

    function _initializedVersion() internal view returns (uint64) {
        return uint64(uint256(vm.load(Batch.HUB, INITIALIZABLE_SLOT)));
    }

    function _word(
        address account
    ) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }
}
