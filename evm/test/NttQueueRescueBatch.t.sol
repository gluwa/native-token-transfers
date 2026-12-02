// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

import {Test} from "forge-std/Test.sol";

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import {IManagerBase} from "../src/interfaces/IManagerBase.sol";
import {OwnableUpgradeable} from "../src/libraries/external/OwnableUpgradeable.sol";
import {NttManagerWethUnwrap} from "../src/NttManager/NttManagerWethUnwrap.sol";
import {NttQueueRescue} from "../src/NttManager/NttQueueRescue.sol";
import {NttQueueRescueBatch as Batch} from "../script/helpers/NttQueueRescueBatch.sol";

/// @dev Has NttQueueRescue's function, owner and pause checks, and immutables, but sends the
///      hub's whole WCTC balance. The earlier checks of the implementation (its size, the error
///      from an unauthorized call, and the immutables) accepted it.
contract LookalikeRescue is NttManagerWethUnwrap {
    constructor()
        NttManagerWethUnwrap(
            Batch.WCTC,
            IManagerBase.Mode.LOCKING,
            Batch.WORMHOLE_CHAIN_ID,
            Batch.RATE_LIMIT_DURATION,
            false
        )
    {}

    function rescueQueuedTransfer(
        uint64,
        address recipient
    ) external onlyOwner whenPaused {
        IERC20(token).transfer(recipient, IERC20(token).balanceOf(address(this)));
    }
}

/// @notice Unit tests of NttQueueRescueBatch: how the batch is encoded, and the checks of the
///         NttQueueRescue implementation and of the recipient. NttQueueRescueFork.t.sol runs the
///         batch on a fork of Creditcoin.
contract NttQueueRescueBatchTest is Test {
    bytes32 constant INITIALIZABLE_SLOT =
        0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00;

    address recipient = makeAddr("recipient");

    // The library's functions are internal. These wrappers make each check its own call, so that
    // vm.expectRevert and try/catch see its revert.

    function checkRescueImplementation(
        address implementation,
        bytes32 expectedCodeHash
    ) external {
        Batch.checkRescueImplementation(implementation, expectedCodeHash);
    }

    function checkSize(
        address implementation
    ) external view {
        Batch.checkSize(implementation);
    }

    function checkRecipient(
        address rescueRecipient,
        address implementation
    ) external pure {
        Batch.checkRecipient(rescueRecipient, implementation);
    }

    function withoutSelector(
        bytes calldata data
    ) external pure returns (bytes memory) {
        return data[4:];
    }

    // ==================== The batch ==============================================================

    function test_hubCalls_matchTheFunctionSignatures() public {
        address rescue = makeAddr("rescue");
        bytes[] memory calls = Batch.hubCalls(rescue, recipient);

        assertEq(calls.length, 5);
        assertEq(calls[0], abi.encodeWithSignature("upgrade(address)", rescue));
        string memory rescueSignature = "rescueQueuedTransfer(uint64,address)";
        assertEq(calls[1], abi.encodeWithSignature(rescueSignature, uint64(750), recipient));
        assertEq(calls[2], abi.encodeWithSignature(rescueSignature, uint64(751), recipient));
        assertEq(calls[3], abi.encodeWithSignature(rescueSignature, uint64(752), recipient));
        assertEq(calls[4], abi.encodeWithSignature("upgrade(address)", Batch.LIVE_IMPLEMENTATION));
    }

    /// @dev Reads the transactions the way MultiSendCallOnly does: operation (1 byte), to (20),
    ///      value (32), data length (32), then the data.
    function test_safeTransactionData_isMultiSendOfTheFiveCalls() public {
        bytes[] memory calls = Batch.hubCalls(makeAddr("rescue"), recipient);
        bytes memory data = Batch.safeTransactionData(calls);
        assertEq(bytes4(data), bytes4(keccak256("multiSend(bytes)")));
        bytes memory transactions = abi.decode(this.withoutSelector(data), (bytes));

        uint256 offset = 0;
        for (uint256 i = 0; i < calls.length; i++) {
            uint256 operation;
            address to;
            uint256 value;
            uint256 length;
            assembly ("memory-safe") {
                let p := add(add(transactions, 32), offset)
                operation := shr(248, mload(p))
                to := shr(96, mload(add(p, 1)))
                value := mload(add(p, 21))
                length := mload(add(p, 53))
            }
            assertEq(operation, 0, "operation: CALL");
            assertEq(to, Batch.HUB, "to: the hub");
            assertEq(value, 0, "value");
            assertEq(length, calls[i].length, "data length");
            bytes memory callData = new bytes(length);
            for (uint256 j = 0; j < length; j++) {
                callData[j] = transactions[offset + 85 + j];
            }
            assertEq(callData, calls[i], "data");
            offset += 85 + length;
        }
        assertEq(offset, transactions.length, "nothing after the fifth call");
    }

    // ==================== The implementation check ===============================================

    function test_checkRescueImplementation_acceptsNttQueueRescueFromAnyDeployer() public {
        address[2] memory deployers = [address(this), makeAddr("deployer")];
        for (uint256 i = 0; i < deployers.length; i++) {
            address rescue = _deployRescue(deployers[i], Batch.WCTC, Batch.WORMHOLE_CHAIN_ID);
            bytes memory code = rescue.code;
            bytes32 initialized = vm.load(rescue, INITIALIZABLE_SLOT);

            this.checkRescueImplementation(rescue, rescue.codehash);
            assertEq(Batch.localRuntimeCode(rescue), code);

            // The builds at the implementation's address leave it as it was.
            assertEq(rescue.code, code);
            assertEq(vm.load(rescue, INITIALIZABLE_SLOT), initialized);
        }
    }

    function test_checkRescueImplementation_rejectsAnotherCodeHash() public {
        address rescue = _deployRescue(address(this), Batch.WCTC, Batch.WORMHOLE_CHAIN_ID);
        bytes32 otherCodeHash = keccak256("another build");

        vm.expectRevert(
            abi.encodeWithSelector(
                Batch.UnexpectedCodeHash.selector, rescue, rescue.codehash, otherCodeHash
            )
        );
        this.checkRescueImplementation(rescue, otherCodeHash);
    }

    /// @dev The recorded hash binds the signers to one deployment, and this shows that the check
    ///      also compares that deployment with the source.
    function test_checkRescueImplementation_rejectsALookalikeWithItsOwnCodeHash() public {
        address lookalike = address(new LookalikeRescue());

        // What the earlier checks looked at.
        Batch.checkImmutables(lookalike);
        vm.expectRevert(
            abi.encodeWithSelector(
                OwnableUpgradeable.OwnableUnauthorizedAccount.selector, address(this)
            )
        );
        LookalikeRescue(payable(lookalike)).rescueQueuedTransfer(0, address(1));

        _assertNotLocalBuild(lookalike);
    }

    function test_checkRescueImplementation_rejectsOtherConstructorArguments() public {
        _assertNotLocalBuild(
            _deployRescue(address(this), makeAddr("another token"), Batch.WORMHOLE_CHAIN_ID)
        );
        _assertNotLocalBuild(_deployRescue(address(this), Batch.WCTC, Batch.WORMHOLE_CHAIN_ID + 1));
    }

    /// @dev An account that doesn't exist has code hash 0, so the hash check alone would pass.
    function test_checkRescueImplementation_rejectsAnAddressWithoutCode() public {
        address empty = makeAddr("empty");
        assertEq(empty.codehash, bytes32(0));
        _assertNotLocalBuild(empty);
    }

    function test_checkSize() public {
        address implementation = makeAddr("implementation");
        vm.expectRevert(
            abi.encodeWithSelector(Batch.UnexpectedCodeSize.selector, implementation, 0)
        );
        this.checkSize(implementation);

        vm.etch(implementation, new bytes(Batch.MAX_CODE_SIZE));
        this.checkSize(implementation);

        vm.etch(implementation, new bytes(Batch.MAX_CODE_SIZE + 1));
        vm.expectRevert(
            abi.encodeWithSelector(
                Batch.UnexpectedCodeSize.selector, implementation, Batch.MAX_CODE_SIZE + 1
            )
        );
        this.checkSize(implementation);
    }

    // ==================== The recipient check ====================================================

    function test_checkRecipient() public {
        address rescue = makeAddr("rescue");
        address[5] memory invalid =
            [address(0), Batch.HUB, Batch.WCTC, Batch.LIVE_IMPLEMENTATION, rescue];
        for (uint256 i = 0; i < invalid.length; i++) {
            vm.expectRevert(
                abi.encodeWithSelector(Batch.InvalidRescueRecipient.selector, invalid[i])
            );
            this.checkRecipient(invalid[i], rescue);
        }
        this.checkRecipient(Batch.SAFE, rescue);
        this.checkRecipient(recipient, rescue);
    }

    // ==================== Helpers ================================================================

    function _deployRescue(
        address deployer,
        address token,
        uint16 chainId
    ) internal returns (address) {
        vm.prank(deployer);
        return address(
            new NttQueueRescue(
                token, IManagerBase.Mode.LOCKING, chainId, Batch.RATE_LIMIT_DURATION, false
            )
        );
    }

    /// @dev Checks `implementation` against its own code hash, so that only the comparison with
    ///      the local build can reject it.
    function _assertNotLocalBuild(
        address implementation
    ) internal {
        bytes32 codeHash = implementation.codehash;
        try this.checkRescueImplementation(implementation, codeHash) {
            fail("accepted");
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), Batch.NotLocalBuild.selector);
            (address rejected, bytes32 rejectedCodeHash, bytes32 localCodeHash) =
                abi.decode(this.withoutSelector(reason), (address, bytes32, bytes32));
            assertEq(rejected, implementation);
            assertEq(rejectedCodeHash, codeHash);
            assertTrue(localCodeHash != codeHash);
        }
    }
}
