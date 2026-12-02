// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

import {Vm} from "forge-std/Vm.sol";

import {IManagerBase} from "../../src/interfaces/IManagerBase.sol";
import {IRateLimiter} from "../../src/interfaces/IRateLimiter.sol";
import {TrimmedAmount, TrimmedAmountLib} from "../../src/libraries/TrimmedAmount.sol";
import {NttManagerWethUnwrap} from "../../src/NttManager/NttManagerWethUnwrap.sol";
import {NttQueueRescue} from "../../src/NttManager/NttQueueRescue.sol";

/// @notice The parts of a Safe 1.4.1 that the rescue uses.
interface ISafe {
    function nonce() external view returns (uint256);

    function getThreshold() external view returns (uint256);

    function getOwners() external view returns (address[] memory);

    function domainSeparator() external view returns (bytes32);

    function getTransactionHash(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address refundReceiver,
        uint256 _nonce
    ) external view returns (bytes32);

    function approveHash(
        bytes32 hashToApprove
    ) external;

    function execTransaction(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address payable refundReceiver,
        bytes memory signatures
    ) external payable returns (bool success);
}

/// @notice Safe's MultiSendCallOnly: runs a list of calls and reverts them all if one fails.
interface IMultiSendCallOnly {
    function multiSend(
        bytes memory transactions
    ) external payable;
}

/// @title NttQueueRescueBatch
/// @notice The SMC-1951 rescue on Creditcoin: the addresses, the queued transfers to rescue, the
///         Safe batch, and the checks to run before deploying or signing. The deploy script, the
///         Safe transaction script and the fork test all use this library, so they build the same
///         batch byte for byte.
library NttQueueRescueBatch {
    using TrimmedAmountLib for TrimmedAmount;

    error WrongChain(uint256 chainId);
    error HubNotPaused();
    error UnexpectedHubImplementation(address implementation);
    error UnexpectedHubOwner(address owner);
    error UnexpectedImmutables(address manager);
    error UnexpectedQueuedTransfer(uint64 sequence, address sender, uint256 amount);
    error UnexpectedCodeSize(address implementation, uint256 size);
    error UnexpectedCodeHash(address implementation, bytes32 codeHash, bytes32 expectedCodeHash);
    error NotLocalBuild(address implementation, bytes32 codeHash, bytes32 localCodeHash);
    error InvalidRescueRecipient(address recipient);

    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @dev NttQueueRescue as built from this checkout, for `vm.getCode`.
    string private constant NTT_QUEUE_RESCUE_ARTIFACT = "NttQueueRescue.sol:NttQueueRescue";
    /// @dev A deployer that won't occur in NttQueueRescue's code by chance. See localRuntimeCode.
    address private constant PLACEHOLDER_DEPLOYER =
        address(uint160(uint256(keccak256("NttQueueRescueBatch placeholder deployer"))));

    uint256 internal constant EVM_CHAIN_ID = 102_030;
    uint16 internal constant WORMHOLE_CHAIN_ID = 59;
    uint64 internal constant RATE_LIMIT_DURATION = 1 days;
    uint256 internal constant MAX_CODE_SIZE = 24_576;

    /// @dev The WCTC hub: the NttManager proxy that holds the queued transfers.
    address internal constant HUB = 0x3FFE9F48E3686A9137f317f357f0C540165868D4;
    /// @dev The hub's implementation (NttManagerWethUnwrap) before and after the batch.
    address internal constant LIVE_IMPLEMENTATION = 0xD6Fe37714f20d24C812E5172CCB733dF77f9BD24;
    /// @dev The hub's owner and pauser: a 3-of-4 Safe, version 1.4.1.
    address internal constant SAFE = 0x478Fdf3dF28BC74BEd6f054E4439713Bc88c26D2;
    /// @dev Safe's canonical MultiSendCallOnly 1.4.1, deployed on Creditcoin.
    address internal constant MULTI_SEND_CALL_ONLY = 0x9641d764fc13c8B624c04430C7356C1C7C8102e2;
    address internal constant WCTC = 0x1f40d7292cFBe5Ed4c66aFc60c72f7b1012673df;

    bytes32 internal constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 internal constant SAFE_TX_TYPEHASH =
        0xbb8310d486368db6bd6f849402fdd73ad53d316b5a4b2644ad6efe0f941286d8;
    /// @dev Safe's `Enum.Operation.DelegateCall`: the Safe runs MultiSendCallOnly as itself.
    uint8 internal constant DELEGATECALL = 1;

    address internal constant SENDER_8E4A = 0x8E4a29Cc696853ADC69b11ed53E14997Fa0C32de;
    address internal constant SENDER_030F = 0x030f333Af6c3F8837f4Dd98515a98A63D38bebE3;

    /// @dev The WCTC that the three transfers locked, together.
    uint256 internal constant TOTAL_AMOUNT = 179_641.61399496 ether;

    struct QueuedTransferToRescue {
        uint64 sequence;
        address sender;
        uint256 amount;
    }

    /// @notice The transfers to rescue, in batch order, with the sender and WCTC amount that each
    ///         queue entry must have.
    function transfersToRescue() internal pure returns (QueuedTransferToRescue[3] memory list) {
        list[0] = QueuedTransferToRescue(750, SENDER_8E4A, 88_660 ether);
        list[1] = QueuedTransferToRescue(751, SENDER_8E4A, 79_560 ether);
        list[2] = QueuedTransferToRescue(752, SENDER_030F, 11_421.61399496 ether);
    }

    /// @notice The five calls to the hub, in batch order: install NttQueueRescue, rescue 750, 751
    ///         and 752 to `recipient`, then switch back to LIVE_IMPLEMENTATION.
    function hubCalls(
        address rescueImplementation,
        address recipient
    ) internal pure returns (bytes[] memory calls) {
        QueuedTransferToRescue[3] memory list = transfersToRescue();
        calls = new bytes[](list.length + 2);
        calls[0] = abi.encodeCall(IManagerBase.upgrade, (rescueImplementation));
        for (uint256 i = 0; i < list.length; i++) {
            calls[i + 1] =
                abi.encodeCall(NttQueueRescue.rescueQueuedTransfer, (list[i].sequence, recipient));
        }
        calls[list.length + 1] = abi.encodeCall(IManagerBase.upgrade, (LIVE_IMPLEMENTATION));
    }

    /// @notice Packs calls to the hub for MultiSendCallOnly. Each call is operation (1 byte,
    ///         0 = CALL), target (20 bytes, the hub), value (32 bytes, 0), data length (32 bytes)
    ///         and data.
    function multiSendTransactions(
        bytes[] memory calls
    ) internal pure returns (bytes memory packed) {
        for (uint256 i = 0; i < calls.length; i++) {
            packed = abi.encodePacked(packed, uint8(0), HUB, uint256(0), calls[i].length, calls[i]);
        }
    }

    /// @notice Data of the Safe transaction: `multiSend` with the packed calls.
    function safeTransactionData(
        bytes[] memory calls
    ) internal pure returns (bytes memory) {
        return abi.encodeCall(IMultiSendCallOnly.multiSend, (multiSendTransactions(calls)));
    }

    /// @notice Data of the rescue batch's Safe transaction.
    function safeTransactionData(
        address rescueImplementation,
        address recipient
    ) internal pure returns (bytes memory) {
        return safeTransactionData(hubCalls(rescueImplementation, recipient));
    }

    /// @notice The safeTxHash that the owners approve: `data` sent to MultiSendCallOnly by
    ///         DELEGATECALL with value 0, at `nonce`, with no gas settings and no refund.
    function safeTransactionHash(
        bytes memory data,
        uint256 nonce
    ) internal view returns (bytes32) {
        return ISafe(SAFE)
            .getTransactionHash(
                MULTI_SEND_CALL_ONLY, 0, data, DELEGATECALL, 0, 0, 0, address(0), address(0), nonce
            );
    }

    /// @notice The EIP-712 struct hash of the same Safe transaction: the "message hash" that a
    ///         hardware wallet shows next to the domain hash.
    function safeMessageHash(
        bytes memory data,
        uint256 nonce
    ) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                SAFE_TX_TYPEHASH,
                MULTI_SEND_CALL_ONLY,
                uint256(0),
                keccak256(data),
                DELEGATECALL,
                uint256(0),
                uint256(0),
                uint256(0),
                address(0),
                address(0),
                nonce
            )
        );
    }

    /// @notice The hub's current implementation, read from the ERC-1967 slot.
    function hubImplementation() internal view returns (address) {
        return address(uint160(uint256(VM.load(HUB, IMPLEMENTATION_SLOT))));
    }

    /// @notice Reverts unless the hub is as the batch expects: on Creditcoin, paused, running
    ///         LIVE_IMPLEMENTATION, owned by the Safe, and holding the three transfers with the
    ///         expected senders and amounts.
    function checkHub() internal view {
        if (block.chainid != EVM_CHAIN_ID) revert WrongChain(block.chainid);

        NttManagerWethUnwrap hub = NttManagerWethUnwrap(payable(HUB));
        if (!hub.isPaused()) revert HubNotPaused();
        address implementation = hubImplementation();
        if (implementation != LIVE_IMPLEMENTATION) {
            revert UnexpectedHubImplementation(implementation);
        }
        if (hub.owner() != SAFE) revert UnexpectedHubOwner(hub.owner());
        checkImmutables(HUB);

        uint8 decimals = hub.tokenDecimals();
        QueuedTransferToRescue[3] memory list = transfersToRescue();
        uint256 total;
        for (uint256 i = 0; i < list.length; i++) {
            IRateLimiter.OutboundQueuedTransfer memory queued =
                hub.getOutboundQueuedTransfer(list[i].sequence);
            uint256 amount = queued.amount.untrim(decimals);
            if (
                queued.txTimestamp == 0 || queued.sender != list[i].sender
                    || amount != list[i].amount
            ) {
                revert UnexpectedQueuedTransfer(list[i].sequence, queued.sender, amount);
            }
            total += amount;
        }
        assert(total == TOTAL_AMOUNT);
    }

    /// @notice Reverts unless `manager` has the hub's token, mode, chain ID, rate-limit duration
    ///         and WETH. The hub's upgrade asserts the first four.
    function checkImmutables(
        address manager
    ) internal view {
        NttManagerWethUnwrap m = NttManagerWethUnwrap(payable(manager));
        if (
            m.token() != WCTC || m.mode() != IManagerBase.Mode.LOCKING
                || m.chainId() != WORMHOLE_CHAIN_ID || m.rateLimitDuration() != RATE_LIMIT_DURATION
                || address(m.weth()) != WCTC
        ) {
            revert UnexpectedImmutables(manager);
        }
    }

    /// @notice Reverts unless `implementation` has code, and no more than the 24,576-byte limit.
    function checkSize(
        address implementation
    ) internal view {
        uint256 size = implementation.code.length;
        if (size == 0 || size > MAX_CODE_SIZE) revert UnexpectedCodeSize(implementation, size);
    }

    /// @notice Reverts unless `implementation` is the NttQueueRescue to install:
    ///         - its runtime code hash is `expectedCodeHash`, the hash recorded for the verified
    ///           deployment, so every signer checks the same code; and
    ///         - its runtime code is, byte for byte, the code that NttQueueRescue from this
    ///           checkout gets when deployed at `implementation` with the hub's constructor
    ///           arguments (see localRuntimeCode), so that code is what this source says.
    ///         Checks of the code's size, functions or immutables can't tell another build apart,
    ///         and the code installed on the hub can move all of the hub's tokens.
    ///         Build with the `rescue` profile: other settings give other code, and so does a
    ///         different set of remappings, through the metadata hash at the end of the code.
    function checkRescueImplementation(
        address implementation,
        bytes32 expectedCodeHash
    ) internal {
        bytes32 codeHash = implementation.codehash;
        if (codeHash != expectedCodeHash) {
            revert UnexpectedCodeHash(implementation, codeHash, expectedCodeHash);
        }
        bytes32 localCodeHash = keccak256(localRuntimeCode(implementation));
        if (localCodeHash != codeHash) {
            revert NotLocalBuild(implementation, codeHash, localCodeHash);
        }
    }

    /// @notice The runtime code that NttQueueRescue, built from this checkout, gets when it is
    ///         deployed at `implementation` with the hub's constructor arguments on this chain.
    ///         The deployer is an immutable too, so it is read from `implementation`'s own code:
    ///         a first build with a placeholder deployer shows where the deployer goes, and the
    ///         second build uses the address found there. If `implementation`'s code isn't the
    ///         same length, or the deployer isn't in the code, the first build is returned.
    ///         Each build runs at `implementation`'s address, which then gets its code back. The
    ///         constructor makes no calls, and on an NttQueueRescue it writes no storage, because
    ///         its initializers are already disabled.
    function localRuntimeCode(
        address implementation
    ) internal returns (bytes memory runtime) {
        bytes memory deployed = implementation.code;
        runtime = _runtimeCodeAt(implementation, PLACEHOLDER_DEPLOYER);
        if (deployed.length != runtime.length) return runtime;

        (bool found, uint256 offset) = _find(runtime, PLACEHOLDER_DEPLOYER);
        if (found) runtime = _runtimeCodeAt(implementation, _addressAt(deployed, offset));
    }

    /// @dev Runs NttQueueRescue's creation code with the hub's constructor arguments, as
    ///      `deployer` deploying it at `at` would, and returns the runtime code it makes.
    function _runtimeCodeAt(
        address at,
        address deployer
    ) private returns (bytes memory runtime) {
        bytes memory original = at.code;
        VM.etch(
            at,
            abi.encodePacked(
                VM.getCode(NTT_QUEUE_RESCUE_ARTIFACT),
                abi.encode(
                    WCTC,
                    IManagerBase.Mode.LOCKING,
                    WORMHOLE_CHAIN_ID,
                    RATE_LIMIT_DURATION,
                    false // skipRateLimiting
                )
            )
        );
        VM.prank(deployer);
        bool success;
        (success, runtime) = at.call("");
        VM.etch(at, original);
        require(success, "NttQueueRescue constructor reverted");
    }

    /// @dev The offset of the first copy of `value`'s 20 bytes in `code`, if there is one.
    function _find(
        bytes memory code,
        address value
    ) private pure returns (bool found, uint256 offset) {
        assembly ("memory-safe") {
            // Solidity doesn't promise that an address's upper 96 bits are zero in assembly.
            let target := and(value, 0xffffffffffffffffffffffffffffffffffffffff)
            let start := add(code, 32)
            // Each offset with 20 bytes left: offset + 20 <= length. As in _addressAt, the word
            // read can run past the end of `code`, and the shift drops those bytes.
            for { let i := 0 } lt(add(i, 19), mload(code)) { i := add(i, 1) } {
                if eq(shr(96, mload(add(start, i))), target) {
                    found := 1
                    offset := i
                    break
                }
            }
        }
    }

    /// @dev The 20 bytes of `code` at `offset`, as an address. `offset + 20` must not be past the
    ///      end of `code`. The word read can run past the end; the shift drops those bytes.
    function _addressAt(
        bytes memory code,
        uint256 offset
    ) private pure returns (address value) {
        assembly ("memory-safe") {
            value := shr(96, mload(add(add(code, 32), offset)))
        }
    }

    /// @notice Reverts if `recipient` can't usefully receive the rescued WCTC.
    function checkRecipient(
        address recipient,
        address rescueImplementation
    ) internal pure {
        if (
            recipient == address(0) || recipient == HUB || recipient == WCTC
                || recipient == LIVE_IMPLEMENTATION || recipient == rescueImplementation
        ) {
            revert InvalidRescueRecipient(recipient);
        }
    }
}
