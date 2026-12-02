// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {TrimmedAmount, TrimmedAmountLib} from "../libraries/TrimmedAmount.sol";
import {NttManagerWethUnwrap} from "./NttManagerWethUnwrap.sol";

/// @title NttQueueRescue
/// @notice NttManagerWethUnwrap plus one owner-only function, `rescueQueuedTransfer`, which
///         removes a queued outbound transfer and sends the tokens it locked to a recipient
///         that the owner chooses.
///
/// @dev    Written for SMC-1951. The owner Safe upgrades the paused WCTC hub on Creditcoin to
///         this contract, rescues the queued transfers, and upgrades the hub back to the
///         previous implementation, all in one batch transaction.
///
///         - Only the owner can call it, and only while the manager is paused. While it is
///           paused, nobody can cancel or complete a queued transfer, so the queue can't change
///           while the owner acts on it.
///         - The queue entry is deleted the same way `cancelOutboundQueuedTransfer` deletes it.
///           A queued transfer never used outbound capacity, so no rate limit changes. Its
///           sequence number is never sent, which leaves a gap, as a cancel does.
///         - It pays the token itself (WCTC) with `safeTransfer`. It doesn't unwrap to the
///           native coin as the normal unlock path does.
///         - It emits `QueuedTransferRescued`, not `OutboundTransferCancelled`, so tools that
///           only watch the standard events won't show the transfer as cancelled.
///         - It adds no storage and no immutables. With the same constructor arguments as the
///           live implementation, the upgrade's immutables check passes in both directions.
///         - LOCKING mode only. In BURNING mode the manager doesn't hold a queued transfer's
///           tokens, so the constructor rejects it.
///
///         It only fits the 24,576-byte limit when built with optimizer_runs = 1
///         (`FOUNDRY_PROFILE=rescue`).
contract NttQueueRescue is NttManagerWethUnwrap {
    using SafeERC20 for IERC20;
    using TrimmedAmountLib for TrimmedAmount;

    /// @notice Emitted when the owner removes a queued outbound transfer and pays out its tokens.
    /// @param sequence The queued transfer's message sequence.
    /// @param sender The address that queued the transfer.
    /// @param recipient The address that received the tokens.
    /// @param amount The amount paid, in the token's decimals.
    event QueuedTransferRescued(
        uint64 indexed sequence, address indexed sender, address recipient, uint256 amount
    );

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

    /// @notice Removes the queued outbound transfer `messageSequence` and sends the tokens it
    ///         locked to `recipient`. Only the owner can call it, and only while paused.
    /// @param messageSequence The sequence of the queued outbound transfer.
    /// @param recipient The address that receives the tokens. Must not be the zero address.
    function rescueQueuedTransfer(
        uint64 messageSequence,
        address recipient
    ) external onlyOwner whenPaused nonReentrant {
        if (recipient == address(0)) {
            revert InvalidRecipient();
        }

        OutboundQueuedTransfer storage queuedTransfer = _getOutboundQueueStorage()[messageSequence];
        if (queuedTransfer.txTimestamp == 0) {
            revert OutboundQueuedTransferNotFound(messageSequence);
        }

        uint256 amount = queuedTransfer.amount.untrim(tokenDecimals());
        emit QueuedTransferRescued(messageSequence, queuedTransfer.sender, recipient, amount);

        delete _getOutboundQueueStorage()[messageSequence];

        IERC20(token).safeTransfer(recipient, amount);
    }
}
