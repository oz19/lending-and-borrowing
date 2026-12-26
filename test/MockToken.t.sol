// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "src/MockToken.sol";

contract MockTokenTest is Test {
    MockToken token;
    address alice = makeAddr("alice");

    function setUp() public {
        token = new MockToken("USD Coin", "USDC", 6, 1000);
    }

    function test_constructor_setsMetadataAndSupply() public view {
        assertEq(token.name(), "USD Coin");
        assertEq(token.symbol(), "USDC");
        assertEq(token.decimals(), 6);
        assertEq(token.balanceOf(address(this)), 1000);
    }

    function test_mint_onlyOwner() public {
        token.mint(alice, 5);
        assertEq(token.balanceOf(alice), 5);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        token.mint(alice, 5);
    }

    function test_burn_reducesSupply() public {
        token.burn(400);
        assertEq(token.totalSupply(), 600);
        assertEq(token.balanceOf(address(this)), 600);
    }
}
