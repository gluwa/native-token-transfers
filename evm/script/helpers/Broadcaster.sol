// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

import {Script} from "forge-std/Script.sol";

/// @dev `vm.isContext` is newer than this repo's forge-std, so its signature is declared here.
interface IForgeContext {
    /// @param context A `VmSafe.ForgeContext` value from newer forge-std, passed as uint8.
    function isContext(
        uint8 context
    ) external view returns (bool);
}

/// @notice Base for scripts that send transactions. They sign with PRIVATE_KEY from .env, which
///         forge loads by itself. When PRIVATE_KEY is unset or empty, the usual wallet flags
///         (`--account`, `--sender`, `--ledger` and so on) apply.
abstract contract Broadcaster is Script {
    error ZeroPrivateKey();

    /// @dev `VmSafe.ForgeContext.ScriptGroup`: `forge script` with or without `--broadcast`.
    uint8 private constant SCRIPT_GROUP = 4;

    function _startBroadcast() internal {
        uint256 key = _privateKey();
        if (key == 0) vm.startBroadcast(); // unset or empty: the wallet flags
        else vm.startBroadcast(key);
    }

    /// @dev Pass the key only to `vm.envUint` and `vm.startBroadcast`, which forge hides in
    ///      traces. Other cheatcodes, such as `vm.parseUint`, print it in `-vvvv` traces.
    function _privateKey() internal view returns (uint256 key) {
        if (!IForgeContext(address(vm)).isContext(SCRIPT_GROUP)) return 0; // forge test ignores .env
        if (bytes(vm.envOr("PRIVATE_KEY", string(""))).length == 0) return 0;
        key = vm.envUint("PRIVATE_KEY"); // needs the 0x prefix
        if (key == 0) revert ZeroPrivateKey();
    }
}
