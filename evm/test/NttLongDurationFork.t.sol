// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {NttManager} from "../src/NttManager/NttManager.sol";
import {NttQueueRescue} from "../src/NttManager/NttQueueRescue.sol";
import {IRateLimiter} from "../src/interfaces/IRateLimiter.sol";
import {PausableUpgradeable} from "../src/libraries/PausableUpgradeable.sol";
import {TransceiverStructs} from "../src/libraries/TransceiverStructs.sol";

contract NttLongDurationForkTest is Test {
    bytes32 private constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 private constant OWNER_SLOT =
        0x9016d09d72d40fdae2fd8ceac6b6234c7706214fd39c1cd1e609a0528c199300;
    bytes32 private constant PAUSE_SLOT = bytes32(uint256(keccak256("Pause.pauseFlag")) - 1);
    bytes32 private constant DIGEST_748 =
        0xaa47d31fc1ad10fe9613fd77354c5e2b07871d94d3324b976702a697b54741ca;
    address private constant RECIPIENT_748 = 0x030f333Af6c3F8837f4Dd98515a98A63D38bebE3;
    address private constant ETH_SAFE = 0x4a8Bd45a33883d2D157D8d0Ac07AAC7cf18BFB16;
    address private constant CC_SAFE = 0x478Fdf3dF28BC74BEd6f054E4439713Bc88c26D2;
    NttManager private constant ETH_MANAGER =
        NttManager(0xF2cCC333B7A3e1bB2da4536A9dA00412555DAD8f);
    NttQueueRescue private constant CC_MANAGER =
        NttQueueRescue(payable(0x3FFE9F48E3686A9137f317f357f0C540165868D4));

    modifier requiresForkRpc(
        string memory rpcVariable
    ) {
        if (bytes(vm.envOr(rpcVariable, string(""))).length == 0) {
            vm.skip(true);
        }
        _;
    }

    function _duration(
        string memory durationVariable
    ) internal view returns (uint64) {
        uint256 duration = vm.envOr(durationVariable, uint256(3650 days));
        require(duration > 1 days && duration <= type(uint64).max, "invalid rehearsal duration");
        return uint64(duration);
    }

    function _implementation(
        address proxy
    ) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT))));
    }

    function _deploy(
        string memory artifactInput,
        uint64 duration
    ) internal returns (address candidate) {
        bytes memory creationCode =
            abi.encodePacked(vm.envBytes(artifactInput), abi.encode(duration));
        assembly ("memory-safe") {
            candidate := create(0, add(creationCode, 0x20), mload(creationCode))
            if iszero(candidate) {
                let ptr := mload(0x40)
                returndatacopy(ptr, 0, returndatasize())
                revert(ptr, returndatasize())
            }
        }
        assertLe(candidate.code.length, 24_576);
    }

    function deployCandidate(
        string memory artifactInput,
        uint64 duration
    ) external returns (address) {
        return _deploy(artifactInput, duration);
    }

    function test_constructorGuards() external {
        if (
            vm.envOr("NTT_ETH_CREATION_CODE", bytes("")).length == 0
                || vm.envOr("NTT_CC_CREATION_CODE", bytes("")).length == 0
        ) vm.skip(true);

        vm.chainId(1);
        vm.expectRevert(bytes4(keccak256("DurationNotExtended()")));
        this.deployCandidate("NTT_ETH_CREATION_CODE", 1 days);
        vm.expectRevert(bytes4(keccak256("WrongDeployment()")));
        this.deployCandidate("NTT_CC_CREATION_CODE", type(uint64).max);

        vm.chainId(102030);
        vm.expectRevert(bytes4(keccak256("DurationNotExtended()")));
        this.deployCandidate("NTT_CC_CREATION_CODE", 1 days);
        vm.expectRevert(bytes4(keccak256("WrongDeployment()")));
        this.deployCandidate("NTT_ETH_CREATION_CODE", type(uint64).max);
    }

    function _assertUpgradeGuards(
        NttManager manager,
        address candidate,
        address safe
    ) private {
        address previous = _implementation(address(manager));
        vm.startPrank(safe);
        manager.unpause();
        vm.expectRevert(PausableUpgradeable.RequireContractIsPaused.selector);
        manager.upgrade(candidate);
        assertEq(_implementation(address(manager)), previous);
        manager.pause();
        vm.stopPrank();

        address otherProxy = address(new ERC1967Proxy(previous, ""));
        vm.store(otherProxy, OWNER_SLOT, vm.load(address(manager), OWNER_SLOT));
        vm.store(otherProxy, PAUSE_SLOT, vm.load(address(manager), PAUSE_SLOT));
        NttManager wrongManager = NttManager(otherProxy);
        assertEq(wrongManager.owner(), safe);
        assertTrue(wrongManager.isPaused());
        vm.expectRevert(bytes4(keccak256("WrongDeployment()")));
        vm.prank(safe);
        wrongManager.upgrade(candidate);
        assertEq(_implementation(otherProxy), previous);
    }

    function _configuration(
        NttManager manager,
        uint16 otherChain
    ) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                manager.owner(),
                manager.pauser(),
                manager.token(),
                manager.mode(),
                manager.chainId(),
                manager.NTT_MANAGER_VERSION(),
                manager.getThreshold(),
                manager.getTransceivers(),
                manager.getPeer(otherChain),
                manager.getPeer(4),
                manager.getInboundLimitParams(otherChain),
                manager.getInboundLimitParams(4),
                manager.getOutboundLimitParams(),
                manager.nextMessageSequence()
            )
        );
    }

    function test_ethereumUpgradePreservesAndDelaysInbound748()
        external
        requiresForkRpc("NTT_ETH_FORK_RPC")
    {
        vm.createSelectFork(vm.envString("NTT_ETH_FORK_RPC"), 26_580_771);
        assertEq(block.chainid, 1);
        address previous = _implementation(address(ETH_MANAGER));
        assertEq(previous, 0xc88aA7BFFB08EfbDf69fa990a3158Aef8e63728b);
        assertEq(ETH_MANAGER.owner(), ETH_SAFE);
        assertTrue(ETH_MANAGER.isPaused());
        assertEq(ETH_MANAGER.rateLimitDuration(), 1 days);
        assertEq(ETH_MANAGER.getCurrentInboundCapacity(59), 0);
        bytes32 config = _configuration(ETH_MANAGER, 59);
        IRateLimiter.InboundQueuedTransfer memory queued =
            ETH_MANAGER.getInboundQueuedTransfer(DIGEST_748);
        assertEq(queued.recipient, RECIPIENT_748);
        assertGt(queued.txTimestamp, 0);
        assertTrue(ETH_MANAGER.isMessageExecuted(DIGEST_748));

        uint64 duration = _duration("NTT_ETH_DURATION");
        address candidate = _deploy("NTT_ETH_CREATION_CODE", duration);
        _assertUpgradeGuards(ETH_MANAGER, candidate, ETH_SAFE);
        vm.prank(ETH_SAFE);
        ETH_MANAGER.upgrade(candidate);
        assertEq(_implementation(address(ETH_MANAGER)), candidate);
        assertTrue(ETH_MANAGER.isPaused());
        assertEq(ETH_MANAGER.rateLimitDuration(), duration);
        assertFalse(ETH_MANAGER.getMigratesImmutables());
        assertEq(_configuration(ETH_MANAGER, 59), config);
        assertEq(
            keccak256(abi.encode(ETH_MANAGER.getInboundQueuedTransfer(DIGEST_748))),
            keccak256(abi.encode(queued))
        );
        assertTrue(ETH_MANAGER.isMessageExecuted(DIGEST_748));
        assertEq(ETH_MANAGER.getCurrentInboundCapacity(59), 0);

        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x01));
        vm.prank(ETH_SAFE);
        ETH_MANAGER.upgrade(previous);
        assertEq(_implementation(address(ETH_MANAGER)), candidate);
        assertTrue(ETH_MANAGER.isPaused());

        uint256 deadline = uint256(queued.txTimestamp) + duration;
        assertLt(block.timestamp, deadline);
        IERC20 token = IERC20(ETH_MANAGER.token());
        uint256 balanceBefore = token.balanceOf(RECIPIENT_748);
        vm.prank(ETH_SAFE);
        ETH_MANAGER.unpause();
        // The CTC token uses a uint48 ERC20Votes clock. A max-uint64 duration expires
        // outside that clock's range, so test the last supported timestamp instead.
        bool canReachDeadline = deadline <= type(uint48).max;
        vm.warp(canReachDeadline ? deadline - 1 : type(uint48).max);
        vm.expectRevert(
            abi.encodeWithSelector(
                IRateLimiter.InboundQueuedTransferStillQueued.selector,
                DIGEST_748,
                uint256(queued.txTimestamp)
            )
        );
        ETH_MANAGER.completeInboundQueuedTransfer(DIGEST_748);
        assertEq(token.balanceOf(RECIPIENT_748), balanceBefore);
        if (!canReachDeadline) {
            assertEq(
                ETH_MANAGER.getInboundQueuedTransfer(DIGEST_748).txTimestamp, queued.txTimestamp
            );
            return;
        }

        vm.warp(deadline);
        ETH_MANAGER.completeInboundQueuedTransfer(DIGEST_748);
        assertEq(token.balanceOf(RECIPIENT_748) - balanceBefore, 4_254.55531754 ether);
        assertEq(ETH_MANAGER.getInboundQueuedTransfer(DIGEST_748).txTimestamp, 0);
        assertTrue(ETH_MANAGER.isMessageExecuted(DIGEST_748));
    }

    function test_creditcoinUpgradePreservesQueueAndRescue()
        external
        requiresForkRpc("NTT_CC_FORK_RPC")
    {
        vm.createSelectFork(vm.envString("NTT_CC_FORK_RPC"), 4_779_543);
        assertEq(block.chainid, 102030);
        address previous = _implementation(address(CC_MANAGER));
        assertEq(previous, 0x5819A46F50e9bC974c4528719cD47C70090Eb239);
        assertEq(CC_MANAGER.owner(), CC_SAFE);
        assertTrue(CC_MANAGER.isPaused());
        assertEq(CC_MANAGER.rateLimitDuration(), 1 days);
        bytes32 config = _configuration(CC_MANAGER, 2);
        bytes32 queue = _creditcoinQueue();
        IRateLimiter.OutboundQueuedTransfer memory queued =
            CC_MANAGER.getOutboundQueuedTransfer(750);
        assertGt(queued.txTimestamp, 0);
        IERC20 token = IERC20(CC_MANAGER.token());
        uint256 hubBalance = token.balanceOf(address(CC_MANAGER));

        uint64 duration = _duration("NTT_CC_DURATION");
        address candidate = _deploy("NTT_CC_CREATION_CODE", duration);
        _assertUpgradeGuards(CC_MANAGER, candidate, CC_SAFE);
        vm.prank(CC_SAFE);
        CC_MANAGER.upgrade(candidate);
        assertEq(_implementation(address(CC_MANAGER)), candidate);
        assertTrue(CC_MANAGER.isPaused());
        assertEq(CC_MANAGER.rateLimitDuration(), duration);
        assertFalse(CC_MANAGER.getMigratesImmutables());
        assertEq(address(CC_MANAGER.weth()), address(token));
        assertEq(_configuration(CC_MANAGER, 2), config);
        assertEq(_creditcoinQueue(), queue);
        assertEq(token.balanceOf(address(CC_MANAGER)), hubBalance);

        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x01));
        vm.prank(CC_SAFE);
        CC_MANAGER.upgrade(previous);
        assertEq(_implementation(address(CC_MANAGER)), candidate);
        assertTrue(CC_MANAGER.isPaused());

        uint256 deadline = uint256(queued.txTimestamp) + duration;
        assertLt(block.timestamp, deadline);
        vm.prank(CC_SAFE);
        CC_MANAGER.unpause();
        vm.expectRevert(
            abi.encodeWithSelector(
                IRateLimiter.OutboundQueuedTransferStillQueued.selector,
                uint64(750),
                uint256(queued.txTimestamp)
            )
        );
        CC_MANAGER.completeOutboundQueuedTransfer(750);
        assertEq(_creditcoinQueue(), queue);
        vm.prank(CC_SAFE);
        CC_MANAGER.pause();

        uint256 safeBalance = token.balanceOf(CC_SAFE);
        vm.prank(CC_SAFE);
        CC_MANAGER.rescueQueuedTransfer(750, CC_SAFE);
        assertEq(CC_MANAGER.getOutboundQueuedTransfer(750).txTimestamp, 0);
        assertEq(token.balanceOf(CC_SAFE) - safeBalance, 88_660 ether);
        assertEq(hubBalance - token.balanceOf(address(CC_MANAGER)), 88_660 ether);
        assertTrue(CC_MANAGER.isPaused());
    }

    function _creditcoinQueue() private view returns (bytes32) {
        return keccak256(
            abi.encode(
                CC_MANAGER.getOutboundQueuedTransfer(736),
                CC_MANAGER.getOutboundQueuedTransfer(749),
                CC_MANAGER.getOutboundQueuedTransfer(750),
                CC_MANAGER.getOutboundQueuedTransfer(751),
                CC_MANAGER.getOutboundQueuedTransfer(752)
            )
        );
    }

    function test_ethereumToCreditcoinReturnRoute()
        external
        requiresForkRpc("NTT_ETH_FORK_RPC")
        requiresForkRpc("NTT_CC_FORK_RPC")
    {
        address holder = makeAddr("bridge holder");
        vm.createSelectFork(vm.envString("NTT_ETH_FORK_RPC"), 26_580_771);
        address ethCandidate = _deploy("NTT_ETH_CREATION_CODE", _duration("NTT_ETH_DURATION"));
        vm.startPrank(ETH_SAFE);
        ETH_MANAGER.upgrade(ethCandidate);
        ETH_MANAGER.setOutboundLimit(10 ether);
        ETH_MANAGER.unpause();
        vm.stopPrank();

        TransceiverStructs.NttManagerMessage memory message = _sendToCreditcoin(holder);
        assertEq(ETH_MANAGER.getCurrentInboundCapacity(59), 0);
        bytes32 digest = TransceiverStructs.nttManagerMessageDigest(2, message);

        vm.createSelectFork(vm.envString("NTT_CC_FORK_RPC"), 4_779_543);
        // Use the Creditcoin profile's artifact so the library link is correct on this fork.
        address ccCandidate = _deploy("NTT_CC_CREATION_CODE", _duration("NTT_CC_DURATION"));
        vm.startPrank(CC_SAFE);
        CC_MANAGER.upgrade(ccCandidate);
        CC_MANAGER.unpause();
        vm.stopPrank();

        uint256 before = holder.balance;
        // The fork exercises manager verification and unlock. Guardians only sign live messages.
        vm.prank(CC_MANAGER.getTransceivers()[0]);
        CC_MANAGER.attestationReceived(2, bytes32(uint256(uint160(address(ETH_MANAGER)))), message);
        assertEq(holder.balance - before, 10 ether);
        assertTrue(CC_MANAGER.isMessageExecuted(digest));
        assertEq(CC_MANAGER.getInboundQueuedTransfer(digest).txTimestamp, 0);
        assertEq(CC_MANAGER.getCurrentOutboundCapacity(), 0);
        _assertCreditcoinOutboundHeld(holder);
    }

    function _assertCreditcoinOutboundHeld(
        address holder
    ) private {
        bytes32 recipient = bytes32(uint256(uint160(holder)));
        uint256 amount = 10 ether;
        uint64 next = CC_MANAGER.nextMessageSequence();
        vm.startPrank(holder);
        CC_MANAGER.weth().deposit{value: amount}();
        CC_MANAGER.weth().approve(address(CC_MANAGER), amount);
        vm.expectRevert(abi.encodeWithSelector(IRateLimiter.NotEnoughCapacity.selector, 0, amount));
        CC_MANAGER.transfer(amount, 2, recipient);
        uint64 queued = CC_MANAGER.transfer(amount, 2, recipient, recipient, true, hex"01000101");
        vm.stopPrank();

        assertEq(queued, next);
        uint64 timestamp = CC_MANAGER.getOutboundQueuedTransfer(queued).txTimestamp;
        assertEq(timestamp, block.timestamp);
        vm.expectRevert(
            abi.encodeWithSelector(
                IRateLimiter.OutboundQueuedTransferStillQueued.selector, queued, uint256(timestamp)
            )
        );
        CC_MANAGER.completeOutboundQueuedTransfer(queued);
    }

    function _sendToCreditcoin(
        address holder
    ) private returns (TransceiverStructs.NttManagerMessage memory message) {
        IERC20 token = IERC20(ETH_MANAGER.token());
        deal(address(token), holder, 10 ether);
        bytes32 recipient = bytes32(uint256(uint160(holder)));
        bytes memory instructions = hex"01000101"; // Skip automatic delivery.
        (, uint256 fee) = ETH_MANAGER.quoteDeliveryPrice(59, instructions);
        vm.deal(holder, fee);
        uint256 supply = token.totalSupply();
        vm.recordLogs();
        vm.startPrank(holder);
        token.approve(address(ETH_MANAGER), 10 ether);
        ETH_MANAGER.transfer{value: fee}(10 ether, 59, recipient, recipient, false, instructions);
        vm.stopPrank();
        assertEq(token.balanceOf(holder), 0);
        assertEq(token.totalSupply(), supply - 10 ether);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].topics[0]
                    == keccak256("LogMessagePublished(address,uint64,uint32,bytes,uint8)")
            ) {
                (,, bytes memory payload,) =
                    abi.decode(logs[i].data, (uint64, uint32, bytes, uint8));
                TransceiverStructs.TransceiverMessage memory envelope;
                (envelope, message) =
                    TransceiverStructs.parseTransceiverAndNttManagerMessage(0x9945ff10, payload);
                assertEq(
                    envelope.sourceNttManagerAddress,
                    bytes32(uint256(uint160(address(ETH_MANAGER))))
                );
                assertEq(
                    envelope.recipientNttManagerAddress,
                    bytes32(uint256(uint160(address(CC_MANAGER))))
                );
                return message;
            }
        }
        revert("Wormhole publication missing");
    }
}
