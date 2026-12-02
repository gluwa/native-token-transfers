// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

import {console2} from "forge-std/Script.sol";

import {IManagerBase} from "../src/interfaces/IManagerBase.sol";
import {NttQueueRescue} from "../src/NttManager/NttQueueRescue.sol";

import {Broadcaster} from "./helpers/Broadcaster.sol";
import {NttQueueRescueBatch as Batch} from "./helpers/NttQueueRescueBatch.sol";

/// @notice Deploys the NttQueueRescue implementation for the WCTC hub on Creditcoin (SMC-1951).
///         It only deploys. The Safe batch from NttQueueRescueSafeTx.s.sol does the upgrade.
///         Record the runtime code hash it prints: the Safe transaction script needs it.
///
///         cd evm
///         FOUNDRY_PROFILE=rescue forge script script/DeployNttQueueRescue.s.sol \
///             --rpc-url https://mainnet3.creditcoin.network --broadcast \
///             --verify --verifier blockscout --verifier-url https://creditcoin.blockscout.com/api/
///
///         Signs with PRIVATE_KEY from .env (see Broadcaster). When run from evm/, forge loads
///         only evm/.env. To use the repository root's .env, run from the root with `--root evm`
///         and the path evm/script/DeployNttQueueRescue.s.sol. Use the `rescue` profile: it builds
///         with optimizer_runs = 1, without which the contract is over the size limit, and links
///         the TransceiverStructs library that the live managers use.
contract DeployNttQueueRescue is Broadcaster {
    function run() external returns (NttQueueRescue rescue) {
        Batch.checkHub();

        _startBroadcast();
        rescue = new NttQueueRescue(
            Batch.WCTC,
            IManagerBase.Mode.LOCKING,
            Batch.WORMHOLE_CHAIN_ID,
            Batch.RATE_LIMIT_DURATION,
            false
        );
        vm.stopBroadcast();

        Batch.checkSize(address(rescue));
        Batch.checkImmutables(address(rescue));

        console2.log("NttQueueRescue:", address(rescue));
        console2.log("Runtime size (bytes):", address(rescue).code.length);
        // NttQueueRescueSafeTx.s.sol takes this as NTT_QUEUE_RESCUE_CODEHASH, once the deployment
        // is verified.
        console2.log("Runtime code hash:", vm.toString(address(rescue).codehash));
    }
}
