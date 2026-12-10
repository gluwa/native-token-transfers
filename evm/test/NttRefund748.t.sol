// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

import {Test} from "forge-std/Test.sol";

import {IManagerBase} from "../src/interfaces/IManagerBase.sol";
import {PausableUpgradeable} from "../src/libraries/PausableUpgradeable.sol";
import {OwnableUpgradeable} from "../src/libraries/external/OwnableUpgradeable.sol";
import {NttManagerWethUnwrap} from "../src/NttManager/NttManagerWethUnwrap.sol";
import {NttRefund748} from "../src/NttManager/NttRefund748.sol";
import {MockWETH9} from "./mocks/MockWETH9.sol";

import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Unit tests for NttRefund748 on a local copy of the WCTC hub: a paused, LOCKING
///         NttManagerWethUnwrap behind a proxy that holds WCTC, owned by a Safe-like address.
contract TestNttRefund748 is Test {
    event SentTransferRefunded(uint64 indexed sequence, address indexed recipient, uint256 amount);

    bytes32 constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 constant REFUNDED_SLOT =
        0x2b65d5fd25106b1f0b572eac352e280a29ab43d312ddd242267e53de4eda55aa;
    uint16 constant CHAIN_ID = 59;
    uint64 constant RATE_LIMIT_DURATION = 1 days;
    address constant SENDER_748 = 0x030f333Af6c3F8837f4Dd98515a98A63D38bebE3;
    uint256 constant AMOUNT_748 = 4_254.55531754 ether;

    MockWETH9 weth;
    NttManagerWethUnwrap liveImplementation;
    NttRefund748 refundImplementation;
    NttRefund748 hub;
    address safe = makeAddr("safe");

    function setUp() public {
        weth = new MockWETH9();
        liveImplementation = new NttManagerWethUnwrap(
            address(weth), IManagerBase.Mode.LOCKING, CHAIN_ID, RATE_LIMIT_DURATION, false
        );
        refundImplementation = new NttRefund748(
            address(weth), IManagerBase.Mode.LOCKING, CHAIN_ID, RATE_LIMIT_DURATION, false
        );
        hub = NttRefund748(payable(address(new ERC1967Proxy(address(liveImplementation), ""))));
        hub.initialize();
        hub.transferOwnership(safe);

        // The hub holds the WCTC that sent transfers locked, 748's among it.
        vm.deal(address(this), 10_000 ether);
        weth.deposit{value: 10_000 ether}();
        weth.transfer(address(hub), 10_000 ether);

        vm.startPrank(safe);
        hub.pause();
        hub.upgrade(address(refundImplementation));
        vm.stopPrank();
    }

    function _implementation() internal view returns (address) {
        return address(uint160(uint256(vm.load(address(hub), IMPLEMENTATION_SLOT))));
    }

    function test_refund_paysTheSenderOnce() public {
        vm.expectEmit(address(hub));
        emit SentTransferRefunded(748, SENDER_748, AMOUNT_748);
        vm.prank(safe);
        hub.refundTransfer748();

        assertEq(weth.balanceOf(SENDER_748), AMOUNT_748);
        assertEq(weth.balanceOf(address(hub)), 10_000 ether - AMOUNT_748);
        assertEq(uint256(vm.load(address(hub), REFUNDED_SLOT)), 1);

        vm.expectRevert(NttRefund748.AlreadyRefunded.selector);
        vm.prank(safe);
        hub.refundTransfer748();
    }

    function test_refund_flagSurvivesUpgrades() public {
        vm.startPrank(safe);
        hub.refundTransfer748();
        hub.upgrade(address(liveImplementation));
        assertEq(_implementation(), address(liveImplementation));
        hub.upgrade(address(refundImplementation));

        vm.expectRevert(NttRefund748.AlreadyRefunded.selector);
        hub.refundTransfer748();
        vm.stopPrank();
        assertEq(weth.balanceOf(SENDER_748), AMOUNT_748);
    }

    function test_refund_onlyOwner() public {
        address notOwner = makeAddr("notOwner");
        vm.expectRevert(
            abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, notOwner)
        );
        vm.prank(notOwner);
        hub.refundTransfer748();
    }

    function test_refund_onlyWhilePaused() public {
        vm.startPrank(safe);
        hub.unpause();
        vm.expectRevert(PausableUpgradeable.RequireContractIsPaused.selector);
        hub.refundTransfer748();
        vm.stopPrank();
    }

    function test_refund_notCallableOnTheImplementationItself() public {
        vm.expectRevert();
        refundImplementation.refundTransfer748();
    }

    function test_constructor_rejectsBurningMode() public {
        vm.expectRevert(abi.encodeWithSignature("InvalidMode(uint8)", uint8(1)));
        new NttRefund748(
            address(weth), IManagerBase.Mode.BURNING, CHAIN_ID, RATE_LIMIT_DURATION, false
        );
    }
}
