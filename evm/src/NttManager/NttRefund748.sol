// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {NttManagerWethUnwrap} from "./NttManagerWethUnwrap.sol";

/// @title NttRefund748
/// @notice NttManagerWethUnwrap plus one owner-only function, `refundTransfer748`, which pays
///         the WCTC that sent transfer 748 locked in the hub back to its sender, once.
///
/// @dev    Transfer 748 left Creditcoin on 2026-12-02 and is queued inbound on Ethereum. Its
///         WCTC is locked in the hub with no queue entry left, so nothing else can pay it back.
///         The owner Safe upgrades the paused WCTC hub to this contract, calls
///         `refundTransfer748`, and upgrades the hub back, in one batch transaction.
///
///         - Call it only after 748 is cancelled on Ethereum, or the sender is paid on both
///           chains: this contract can't see the Ethereum side.
///         - Only the owner can call it, and only while the manager is paused.
///         - It adds no immutables. The flag that blocks a second refund lives in its own slot,
///           so it survives later upgrades and can't collide with other storage.
///         - It pays the token itself (WCTC) with `safeTransfer`, like `rescueQueuedTransfer`.
///
///         Build it with `FOUNDRY_PROFILE=rescue` (optimizer_runs = 1, Creditcoin library link).
contract NttRefund748 is NttManagerWethUnwrap {
    using SafeERC20 for IERC20;

    uint64 internal constant REFUND_SEQUENCE = 748;
    address internal constant REFUND_RECIPIENT = 0x030f333Af6c3F8837f4Dd98515a98A63D38bebE3;
    uint256 internal constant REFUND_AMOUNT = 4_254.55531754 ether;
    /// @dev Set once 748 is refunded: storage slot
    ///      0x2b65d5fd25106b1f0b572eac352e280a29ab43d312ddd242267e53de4eda55aa, readable off-chain.
    bytes32 private constant REFUNDED_SLOT = bytes32(uint256(keccak256("ntt.refund748")) - 1);

    /// @notice Transfer 748 has already been refunded.
    error AlreadyRefunded();

    /// @notice Emitted when the owner pays a sent transfer's locked tokens back to its sender.
    /// @param sequence The sent transfer's message sequence.
    /// @param recipient The address that received the tokens.
    /// @param amount The amount paid, in the token's decimals.
    event SentTransferRefunded(uint64 indexed sequence, address indexed recipient, uint256 amount);

    constructor(
        address _token,
        Mode _mode,
        uint16 _chainId,
        uint64 _rateLimitDuration,
        bool _skipRateLimiting
    ) NttManagerWethUnwrap(_token, _mode, _chainId, _rateLimitDuration, _skipRateLimiting) {
        if (_mode != Mode.LOCKING) {
            revert InvalidMode(uint8(_mode));
        }
    }

    /// @notice Pays transfer 748's locked WCTC back to its sender, once. Only the owner can call
    ///         it, and only while paused.
    function refundTransfer748() external onlyOwner whenPaused {
        bytes32 slot = REFUNDED_SLOT;
        bool refunded;
        assembly ("memory-safe") {
            refunded := sload(slot)
            sstore(slot, 1)
        }
        if (refunded) {
            revert AlreadyRefunded();
        }

        emit SentTransferRefunded(REFUND_SEQUENCE, REFUND_RECIPIENT, REFUND_AMOUNT);

        IERC20(token).safeTransfer(REFUND_RECIPIENT, REFUND_AMOUNT);
    }
}
