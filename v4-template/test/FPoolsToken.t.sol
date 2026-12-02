// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {FPoolsToken} from "../src/FPoolsToken.sol";

contract FPoolsTokenTest is Test {
    FPoolsToken internal synth;
    address internal hook = address(0x1111);

    function setUp() public {
        synth = new FPoolsToken("TSx5", "TSx5");
    }

    function test_setMinter_oneShotThenLocked() public {
        synth.setMinter(hook);
        assertEq(synth.minter(), hook);

        vm.expectRevert(FPoolsToken.MinterAlreadySet.selector);
        synth.setMinter(address(this));

        vm.expectRevert(FPoolsToken.MinterAlreadySet.selector);
        synth.setMinter(hook);
    }

    function test_setMinter_rejectsZero() public {
        vm.expectRevert(FPoolsToken.ZeroMinter.selector);
        synth.setMinter(address(0));
    }

    function test_setMinter_onlyOwner() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBAD)));
        synth.setMinter(hook);
    }

    function test_onlyMinterCanMintAndBurn() public {
        synth.setMinter(hook);
        vm.prank(hook);
        synth.mint(address(this), 1e18);
        assertEq(synth.balanceOf(address(this)), 1e18);

        vm.expectRevert(FPoolsToken.NotMinter.selector);
        synth.mint(address(this), 1);

        vm.prank(hook);
        synth.burn(address(this), 1e18);
        assertEq(synth.balanceOf(address(this)), 0);
    }
}
