// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

import {NttQueueRescue} from "./NttQueueRescue.sol";

/// @notice Replaces the Creditcoin WCTC hub's immutable queue duration.
contract NttQueueRescueLongDuration is NttQueueRescue {
    address private constant HUB = 0x3FFE9F48E3686A9137f317f357f0C540165868D4;
    address private constant WCTC = 0x1f40d7292cFBe5Ed4c66aFc60c72f7b1012673df;

    error WrongDeployment();
    error DurationNotExtended();

    constructor(
        uint64 duration
    ) NttQueueRescue(WCTC, Mode.LOCKING, 59, duration, false) {
        if (block.chainid != 102030) revert WrongDeployment();
        if (duration <= 1 days) revert DurationNotExtended();
    }

    function _migrate() internal override whenPaused {
        if (address(this) != HUB) revert WrongDeployment();
        super._migrate();
        // The other immutables are pinned to those of the live Creditcoin hub.
        _setMigratesImmutables(true);
    }
}
