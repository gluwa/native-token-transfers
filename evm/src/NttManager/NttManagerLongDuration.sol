// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

import {NttManager} from "./NttManager.sol";

/// @notice Replaces the Ethereum CTC manager's immutable queue duration.
contract NttManagerLongDuration is NttManager {
    address private constant MANAGER = 0xF2cCC333B7A3e1bB2da4536A9dA00412555DAD8f;
    address private constant CTC = 0xeB32AD88b09fB94129a8B972876Ad02EaAc91E53;

    error WrongDeployment();
    error DurationNotExtended();

    constructor(
        uint64 duration
    ) NttManager(CTC, Mode.BURNING, 2, duration, false) {
        if (block.chainid != 1) revert WrongDeployment();
        if (duration <= 1 days) revert DurationNotExtended();
    }

    function NTT_MANAGER_VERSION() public pure override returns (string memory) {
        return "1.1.0";
    }

    function _migrate() internal override whenPaused {
        if (address(this) != MANAGER) revert WrongDeployment();
        super._migrate();
        // The other immutables are pinned to those of the live Ethereum manager.
        _setMigratesImmutables(true);
    }
}
