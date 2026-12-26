// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "src/LendingProtocol.sol";
import "src/MockToken.sol";
import "./MockPriceFeed.sol";

contract LendingProtocolTest is Test {
    LendingProtocol protocol;
    MockToken weth;
    MockToken usdc;
    MockPriceFeed wethFeed;
    MockPriceFeed usdcFeed;

    address lender = makeAddr("lender");
    address alice = makeAddr("alice");
    address liquidator = makeAddr("liquidator");

    function setUp() public {
        vm.warp(1_700_000_000);
        protocol = new LendingProtocol();
        weth = new MockToken("Wrapped Ether", "WETH", 18, 0);
        usdc = new MockToken("USD Coin", "USDC", 6, 0);
        wethFeed = new MockPriceFeed(8, 2000e8);
        usdcFeed = new MockPriceFeed(8, 1e8);
        protocol.addMarket(address(weth), address(wethFeed), 7500, 8000, 500);
        protocol.addMarket(address(usdc), address(usdcFeed), 8000, 8500, 1000);

        _fund(usdc, lender, 100_000e6);
        vm.prank(lender);
        protocol.deposit(address(usdc), 100_000e6);
        _fund(weth, alice, 10e18);
        _fund(usdc, liquidator, 100_000e6);
    }

    function _fund(MockToken token, address user, uint256 amount) internal {
        token.mint(user, amount);
        vm.prank(user);
        token.approve(address(protocol), type(uint256).max);
    }

    /**
     * @dev Deposits 10 WETH ($20,000) and borrows USDC as alice.
     */
    function _openPosition(uint256 borrowed) internal {
        vm.startPrank(alice);
        protocol.deposit(address(weth), 10e18);
        protocol.borrow(address(usdc), borrowed);
        vm.stopPrank();
    }

    function _expectNotOwner() internal {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
    }

    // ---------------------------------------------------------------- markets

    function test_addMarket_storesConfigAndEmits() public {
        MockToken dai = new MockToken("Dai", "DAI", 18, 0);
        vm.expectEmit(address(protocol));
        emit LendingProtocol.MarketAdded(address(dai), address(usdcFeed), 7000, 7500);
        vm.expectEmit(address(protocol));
        emit LendingProtocol.RatesUpdated(address(dai), 300);
        protocol.addMarket(address(dai), address(usdcFeed), 7000, 7500, 300);

        assertEq(protocol.supportedTokens(2), address(dai));
        assertEq(protocol.getPrice(address(dai)), 1e18);
        assertEq(protocol.getSupplyRate(address(dai)), 0);
    }

    function test_addMarket_reverts() public {
        MockToken dai = new MockToken("Dai", "DAI", 18, 0);
        vm.expectRevert("Invalid token address");
        protocol.addMarket(address(0), address(usdcFeed), 7000, 7500, 0);
        vm.expectRevert("Market already exists");
        protocol.addMarket(address(weth), address(wethFeed), 7000, 7500, 0);
        vm.expectRevert("Invalid price feed address");
        protocol.addMarket(address(dai), address(0), 7000, 7500, 0);
        vm.expectRevert("Invalid borrow rate");
        protocol.addMarket(address(dai), address(usdcFeed), 7000, 7500, 10_001);
        _expectNotOwner();
        protocol.addMarket(address(dai), address(usdcFeed), 7000, 7500, 0);
    }

    function test_updateMarket_accruesAtOldRateFirst() public {
        _openPosition(10_000e6);
        skip(365 days);
        MockPriceFeed newFeed = new MockPriceFeed(18, 0.99e18);
        vm.expectEmit(address(protocol));
        emit LendingProtocol.InterestAccrued(address(usdc), 1_000e6);
        vm.expectEmit(address(protocol));
        emit LendingProtocol.MarketUpdated(address(usdc), address(newFeed), 5000, 6000);
        vm.expectEmit(address(protocol));
        emit LendingProtocol.RatesUpdated(address(usdc), 0);
        protocol.updateMarket(address(usdc), address(newFeed), 5000, 6000, 0);

        assertEq(protocol.getPrice(address(usdc)), 0.99e18);
        skip(365 days);
        assertApproxEqAbs(protocol.getUserDebt(alice, address(usdc)), 11_000e6, 1);
    }

    function test_updateMarket_reverts() public {
        vm.expectRevert("Market is not active");
        protocol.updateMarket(alice, address(usdcFeed), 5000, 6000, 0);
        _expectNotOwner();
        protocol.updateMarket(address(usdc), address(usdcFeed), 5000, 6000, 0);
    }

    function test_getSupplyRate_followsUtilization() public {
        _openPosition(10_000e6); // 10% of the market lent out at 10%
        assertEq(protocol.getSupplyRate(address(usdc)), 100);
    }

    function test_pauseAndUnpause() public {
        protocol.pause();
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(alice);
        protocol.deposit(address(weth), 1);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(lender);
        protocol.withdraw(address(usdc), 1);

        protocol.unpause();
        vm.prank(alice);
        protocol.deposit(address(weth), 1);
        assertEq(protocol.getUserDeposit(alice, address(weth)), 1);

        _expectNotOwner();
        protocol.pause();
        _expectNotOwner();
        protocol.unpause();
    }

    // ------------------------------------------------------ deposit / withdraw

    function test_deposit_transfersAndEmits() public {
        vm.expectEmit(address(protocol));
        emit LendingProtocol.Deposit(alice, address(weth), 4e18);
        vm.prank(alice);
        protocol.deposit(address(weth), 4e18);
        assertEq(weth.balanceOf(address(protocol)), 4e18);
        assertEq(protocol.getUserDeposit(alice, address(weth)), 4e18);
    }

    function test_deposit_reverts() public {
        vm.expectRevert("Amount must be greater than zero");
        protocol.deposit(address(weth), 0);
        vm.expectRevert("Market is not active");
        protocol.deposit(alice, 1);
    }

    function test_withdraw_partialWithDebtStaysWithinLimit() public {
        _openPosition(7_500e6); // needs 5 WETH of collateral
        assertTrue(protocol.canWithdraw(alice, address(weth), 5e18));
        assertFalse(protocol.canWithdraw(alice, address(weth), 5e18 + 1));

        vm.startPrank(alice);
        vm.expectRevert("User would make the position unsafe");
        protocol.withdraw(address(weth), 5e18 + 1);
        vm.expectEmit(address(protocol));
        emit LendingProtocol.Withdraw(alice, address(weth), 5e18);
        protocol.withdraw(address(weth), 5e18);
        vm.stopPrank();
        assertEq(weth.balanceOf(alice), 5e18);
        assertEq(protocol.getUserDeposit(alice, address(weth)), 5e18);
    }

    function test_withdraw_reverts() public {
        assertFalse(protocol.canWithdraw(alice, address(weth), 1));
        vm.startPrank(alice);
        vm.expectRevert("Not enough balance");
        protocol.withdraw(address(weth), 1);
        vm.expectRevert("Amount must be greater than zero");
        protocol.withdraw(address(weth), 0);
        vm.stopPrank();
    }

    // --------------------------------------------------------- borrow / repay

    function test_borrow_transfersAndEmits() public {
        vm.startPrank(alice);
        protocol.deposit(address(weth), 10e18);
        assertTrue(protocol.canBorrow(alice, address(usdc), 15_000e6));
        assertFalse(protocol.canBorrow(alice, address(usdc), 15_000e6 + 1));
        vm.expectEmit(address(protocol));
        emit LendingProtocol.Borrow(alice, address(usdc), 15_000e6);
        protocol.borrow(address(usdc), 15_000e6);
        vm.stopPrank();
        assertEq(usdc.balanceOf(alice), 15_000e6);
        assertEq(protocol.getUserDebt(alice, address(usdc)), 15_000e6);
        assertEq(protocol.getAvailableLiquidity(address(usdc)), 85_000e6);
    }

    function test_borrow_revertsOnZero() public {
        vm.expectRevert("Amount must be greater than zero");
        protocol.borrow(address(usdc), 0);
    }

    function test_getCollateralizationRatio() public {
        assertEq(protocol.getCollateralizationRatio(alice), type(uint256).max);
        _openPosition(10_000e6); // $16,000 liquidation limit
        assertEq(protocol.getCollateralizationRatio(alice), 16_000);
    }

    function test_repay_partialAndExcessNotCharged() public {
        _openPosition(10_000e6);
        vm.startPrank(alice);
        usdc.approve(address(protocol), type(uint256).max);
        vm.expectEmit(address(protocol));
        emit LendingProtocol.Repay(alice, address(usdc), 4_000e6);
        protocol.repay(address(usdc), 4_000e6);
        assertEq(protocol.getUserDebt(alice, address(usdc)), 6_000e6);

        usdc.approve(address(protocol), type(uint256).max);
        protocol.repay(address(usdc), 9_000e6);
        vm.stopPrank();
        assertEq(protocol.getUserDebt(alice, address(usdc)), 0);
        assertEq(usdc.balanceOf(alice), 0);
    }

    function test_repay_reverts() public {
        vm.startPrank(alice);
        vm.expectRevert("Amount must be greater than zero");
        protocol.repay(address(usdc), 0);
        vm.expectRevert("No debt to repay");
        protocol.repay(address(usdc), 1);
        vm.stopPrank();
    }

    // ------------------------------------------------------------ liquidation

    function test_liquidate_seizesMostValuableCollateral() public {
        _fund(usdc, alice, 1_000e6);
        vm.prank(alice);
        protocol.deposit(address(usdc), 1_000e6);
        _openPosition(15_000e6);
        wethFeed.setPrice(1600e8);

        vm.expectEmit(address(protocol));
        emit LendingProtocol.Liquidate(liquidator, alice, address(usdc), 1_600e6, address(weth), 1.05e18);
        vm.prank(liquidator);
        protocol.liquidate(alice, address(usdc), 1_600e6);
        assertEq(weth.balanceOf(liquidator), 1.05e18);
        assertApproxEqAbs(protocol.getUserDebt(alice, address(usdc)), 13_400e6, 1);
        assertEq(protocol.getUserDeposit(alice, address(usdc)), 1_000e6);
    }

    function test_liquidate_reverts() public {
        vm.startPrank(liquidator);
        vm.expectRevert("Amount must be greater than zero");
        protocol.liquidate(alice, address(usdc), 0);
        vm.expectRevert("No debt to liquidate");
        protocol.liquidate(alice, address(usdc), 1);
        vm.stopPrank();
    }

    function test_liquidate_badDebtRemainsWithoutCollateral() public {
        _openPosition(15_000e6);
        wethFeed.setPrice(1050e8);
        vm.startPrank(liquidator);
        protocol.liquidate(alice, address(usdc), type(uint256).max);
        vm.expectRevert("No collateral to seize");
        protocol.liquidate(alice, address(usdc), 1);
        vm.stopPrank();
        assertGt(protocol.getUserDebt(alice, address(usdc)), 0);
    }

    function test_liquidate_revertsWhenCollateralIsLentOut() public {
        _openPosition(15_000e6);
        address bob = makeAddr("bob");
        _fund(usdc, bob, 40_000e6);
        vm.startPrank(bob);
        protocol.deposit(address(usdc), 40_000e6);
        protocol.borrow(address(weth), 10e18);
        vm.stopPrank();

        wethFeed.setPrice(1800e8);
        vm.prank(liquidator);
        vm.expectRevert("Insufficient liquidity");
        protocol.liquidate(alice, address(usdc), 1_000e6);
    }
}
