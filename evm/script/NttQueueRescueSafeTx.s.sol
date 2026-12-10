// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

import {Script, console2} from "forge-std/Script.sol";

import {ISafe, NttQueueRescueBatch as Batch} from "./helpers/NttQueueRescueBatch.sol";

/// @notice Prints the Safe transaction for the SMC-1951 rescue batch, after checking the hub, the
///         deployed NttQueueRescue and the recipient. It sends nothing.
///
///         cd evm
///         NTT_QUEUE_RESCUE=0x... NTT_QUEUE_RESCUE_CODEHASH=0x... RESCUE_RECIPIENT=0x... \
///             FOUNDRY_PROFILE=rescue forge script script/NttQueueRescueSafeTx.s.sol \
///             --rpc-url https://mainnet3.creditcoin.network
///
///         NTT_QUEUE_RESCUE is the implementation from DeployNttQueueRescue.s.sol, and
///         NTT_QUEUE_RESCUE_CODEHASH its runtime code hash, as recorded once the deployment was
///         verified. Creditcoin's RPC has no eth_getProof, so `cast codehash` fails there; this
///         gives the same hash:
///             cast keccak "$(cast code $NTT_QUEUE_RESCUE --rpc-url https://mainnet3.creditcoin.network)"
///         RESCUE_RECIPIENT receives the WCTC. SAFE_NONCE is optional and defaults to the Safe's
///         current nonce.
///
///         Before it prints anything, the script stops unless the code at NTT_QUEUE_RESCUE has
///         that hash and is, byte for byte, NttQueueRescue as this checkout builds it with the
///         `rescue` profile. Run it from the reviewed commit.
///
///         The batch is one Safe transaction: a DELEGATECALL to MultiSendCallOnly that makes five
///         calls to the hub. Never split it into separate Safe transactions.
contract NttQueueRescueSafeTx is Script {
    function run() external returns (bytes memory data, uint256 nonce, bytes32 safeTxHash) {
        address rescueImplementation = vm.envAddress("NTT_QUEUE_RESCUE");
        bytes32 expectedCodeHash = vm.envBytes32("NTT_QUEUE_RESCUE_CODEHASH");
        address recipient = vm.envAddress("RESCUE_RECIPIENT");
        nonce = vm.envOr("SAFE_NONCE", ISafe(Batch.SAFE).nonce());

        Batch.checkHub();
        Batch.checkSize(rescueImplementation);
        Batch.checkRescueImplementation(rescueImplementation, expectedCodeHash);
        Batch.checkRecipient(recipient, rescueImplementation);

        bytes[] memory calls = Batch.hubCalls(rescueImplementation, recipient);
        data = Batch.safeTransactionData(calls);
        safeTxHash = Batch.safeTransactionHash(data, nonce);
        bytes32 domainHash = ISafe(Batch.SAFE).domainSeparator();
        bytes32 messageHash = Batch.safeMessageHash(data, nonce);
        require(
            keccak256(abi.encodePacked(bytes1(0x19), bytes1(0x01), domainHash, messageHash))
                == safeTxHash,
            "safeTxHash mismatch"
        );

        console2.log("NttQueueRescue:", rescueImplementation);
        console2.log("  runtime code hash:", vm.toString(expectedCodeHash));
        console2.log("  matches NttQueueRescue as this checkout builds it");
        console2.log("");
        console2.log("Calls to the hub", Batch.HUB, "(value 0 each):");
        console2.log("  1. upgrade(NttQueueRescue)", rescueImplementation);
        Batch.QueuedTransferToRescue[3] memory list = Batch.transfersToRescue();
        for (uint256 i = 0; i < list.length; i++) {
            console2.log(
                string.concat(
                    "  ",
                    vm.toString(i + 2),
                    ". rescueQueuedTransfer(",
                    vm.toString(uint256(list[i].sequence)),
                    ", recipient): WCTC wei"
                ),
                list[i].amount
            );
        }
        console2.log("  5. upgrade(live implementation)", Batch.LIVE_IMPLEMENTATION);
        for (uint256 i = 0; i < calls.length; i++) {
            console2.log(
                string.concat("  call ", vm.toString(i + 1), " data:"), vm.toString(calls[i])
            );
        }
        console2.log("Recipient:", recipient);
        console2.log("Total WCTC wei:", Batch.TOTAL_AMOUNT);
        console2.log("");
        console2.log("Safe transaction:");
        console2.log("  safe:          ", Batch.SAFE);
        console2.log("  to:            ", Batch.MULTI_SEND_CALL_ONLY);
        console2.log("  value:          0");
        console2.log("  operation:      1 (DELEGATECALL)");
        console2.log("  safeTxGas, baseGas, gasPrice: 0; gasToken, refundReceiver: 0x0");
        console2.log("  nonce:         ", nonce);
        console2.log("  data:          ", vm.toString(data));
        console2.log("  safeTxHash:    ", vm.toString(safeTxHash));
        console2.log("  domain hash:   ", vm.toString(domainHash));
        console2.log("  message hash:  ", vm.toString(messageHash));
    }
}
