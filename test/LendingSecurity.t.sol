// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import "src/LendingProtocol.sol";
import "src/MockToken.sol";
import "./MockPriceFeed.sol";

/**
 * @dev Token that burns 10% of every transfer.
 */
contract FeeToken is MockToken {
    constructor() MockToken("Fee", "FEE", 18, 0) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            super._update(from, address(0), value / 10);
            value -= value / 10;
        }
        super._update(from, to, value);
    }
}

/**
 * @dev Regression tests for the issues found in the security analysis.
 */
contract LendingSecurityTest is Test {
    LendingProtocol protocol;
    MockToken weth;
    MockToken usdc;
    MockPriceFeed wethFeed;
    MockPriceFeed usdcFeed;

    address lender = makeAddr("lender");
    address liquidator = makeAddr("liquidator");
    address alice;
    uint256 aliceKey;

    function setUp() public {
        vm.warp(1_700_000_000);
        (alice, aliceKey) = makeAddrAndKey("alice");
        protocol = new LendingProtocol();
        weth = new MockToken("Wrapped Ether", "WETH", 18, 0);
        usdc = new MockToken("USD Coin", "USDC", 6, 0);
        wethFeed = new MockPriceFeed(8, 2000e8);
        usdcFeed = new MockPriceFeed(8, 1e8);
        protocol.addMarket(address(weth), address(wethFeed), 7500, 8000, 500);
        protocol.addMarket(address(usdc), address(usdcFeed), 8000, 8500, 1000);

        _fund(usdc, lender, 1_000_000e6);
        vm.prank(lender);
        protocol.deposit(address(usdc), 1_000_000e6);
        _fund(usdc, liquidator, 1_000_000e6);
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
        _fund(weth, alice, 10e18);
        vm.startPrank(alice);
        protocol.deposit(address(weth), 10e18);
        protocol.borrow(address(usdc), borrowed);
        vm.stopPrank();
    }

    function _refreshPrices() internal {
        wethFeed.setPrice(wethFeed.answer());
        usdcFeed.setPrice(usdcFeed.answer());
    }

    function test_borrow_limitUsesPricesAndDecimals() public {
        _openPosition(15_000e6);
        vm.prank(alice);
        vm.expectRevert("Borrow would exceed collateral limit");
        protocol.borrow(address(usdc), 1);
        assertFalse(protocol.isLiquidatable(alice));
    }

    function test_borrow_dustCannotDrainMarket() public {
        _fund(weth, alice, 1e12);
        vm.startPrank(alice);
        protocol.deposit(address(weth), 1e12);
        vm.expectRevert("Borrow would exceed collateral limit");
        protocol.borrow(address(usdc), 1_000_000e6);
        vm.stopPrank();
    }

    function test_prices_rejectStaleAndInvalid() public {
        _openPosition(1000e6);
        skip(25 hours + 1);
        vm.expectRevert("Stale price");
        protocol.isLiquidatable(alice);
        wethFeed.setPrice(0);
        vm.expectRevert("Invalid price");
        protocol.getPrice(address(weth));

        // Lenders without debt do not depend on the feeds
        vm.prank(lender);
        protocol.withdraw(address(usdc), 1000e6);
    }

    function test_liquidate_fullDebtWithBonus() public {
        _openPosition(15_000e6);
        wethFeed.setPrice(1800e8); // $18,000 of collateral, limit $14,400
        assertTrue(protocol.isLiquidatable(alice));
        vm.prank(liquidator);
        protocol.liquidate(alice, address(usdc), type(uint256).max);
        assertEq(protocol.getUserDebt(alice, address(usdc)), 0);
        assertApproxEqAbs(weth.balanceOf(liquidator), 8.75e18, 1e12); // 15,000 * 1.05 / 1,800
        assertEq(usdc.balanceOf(liquidator), 985_000e6);
    }

    function test_liquidate_partialWhenCollateralIsShort() public {
        _openPosition(15_000e6);
        wethFeed.setPrice(1050e8); // $10,500 of collateral covers $10,000 of debt
        vm.prank(liquidator);
        protocol.liquidate(alice, address(usdc), type(uint256).max);
        assertEq(weth.balanceOf(liquidator), 10e18);
        assertEq(protocol.getUserDeposit(alice, address(weth)), 0);
        assertApproxEqAbs(protocol.getUserDebt(alice, address(usdc)), 5_000e6, 1);
    }

    function test_liquidate_revertsWhenSafe() public {
        _openPosition(15_000e6);
        vm.prank(liquidator);
        vm.expectRevert("Position is not liquidatable");
        protocol.liquidate(alice, address(usdc), 1);
    }

    function test_interest_isPaidByBorrowersToDepositors() public {
        _openPosition(10_000e6);
        skip(365 days);
        _refreshPrices();
        assertApproxEqAbs(protocol.getUserDebt(alice, address(usdc)), 11_000e6, 1);
        assertApproxEqAbs(protocol.getUserDeposit(lender, address(usdc)), 1_001_000e6, 1);

        _fund(usdc, alice, 1_000e6 + 1);
        vm.startPrank(alice);
        protocol.repay(address(usdc), type(uint256).max);
        protocol.withdraw(address(weth), type(uint256).max);
        vm.stopPrank();
        assertEq(protocol.getUserDebt(alice, address(usdc)), 0);
        assertEq(weth.balanceOf(alice), 10e18);

        vm.prank(lender);
        protocol.withdraw(address(usdc), type(uint256).max);
        assertApproxEqAbs(usdc.balanceOf(lender), 1_001_000e6, 1);
    }

    function test_interest_canMakePositionLiquidatable() public {
        _openPosition(15_000e6);
        skip(365 days);
        _refreshPrices();
        assertTrue(protocol.isLiquidatable(alice));
    }

    function test_pause_allowsRepayAndLiquidate() public {
        _openPosition(15_000e6);
        protocol.pause();
        vm.startPrank(alice);
        usdc.approve(address(protocol), 100e6);
        protocol.repay(address(usdc), 100e6);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        protocol.borrow(address(usdc), 1);
        vm.stopPrank();

        wethFeed.setPrice(1500e8);
        vm.prank(liquidator);
        protocol.liquidate(alice, address(usdc), 1000e6);
        assertEq(protocol.getUserDebt(alice, address(usdc)), 13_900e6);
    }

    function _sign(address target, uint256 amount, uint256 nonce, uint256 deadline)
        internal
        view
        returns (LendingProtocol.SignatureData memory)
    {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("LendingProtocol"),
                keccak256("1"),
                block.chainid,
                target
            )
        );
        bytes32 data = keccak256(
            abi.encode(
                keccak256("Deposit(address user,address token,uint256 amount,uint256 nonce,uint256 deadline)"),
                alice,
                address(weth),
                amount,
                nonce,
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(aliceKey, keccak256(abi.encodePacked("\x19\x01", domain, data)));
        return LendingProtocol.SignatureData(nonce, deadline, abi.encodePacked(r, s, v));
    }

    function test_depositWithSignature_relayedOnce() public {
        _fund(weth, alice, 2e18);
        LendingProtocol.SignatureData memory sig = _sign(address(protocol), 1e18, 0, block.timestamp);
        vm.startPrank(liquidator);
        protocol.depositWithSignature(alice, address(weth), 1e18, sig);
        assertEq(protocol.getUserDeposit(alice, address(weth)), 1e18);
        vm.expectRevert("Invalid nonce");
        protocol.depositWithSignature(alice, address(weth), 1e18, sig);

        sig = _sign(address(0xBEEF), 1e18, 1, block.timestamp);
        vm.expectRevert("Invalid signature");
        protocol.depositWithSignature(alice, address(weth), 1e18, sig);

        sig = _sign(address(protocol), 1e18, 1, block.timestamp - 1);
        vm.expectRevert("Signature expired");
        protocol.depositWithSignature(alice, address(weth), 1e18, sig);
        vm.stopPrank();
    }

    function test_deposit_creditsReceivedAmount() public {
        FeeToken fee = new FeeToken();
        protocol.addMarket(address(fee), address(usdcFeed), 5000, 6000, 0);
        _fund(fee, alice, 100e18);
        vm.prank(alice);
        protocol.deposit(address(fee), 100e18);
        assertEq(protocol.getUserDeposit(alice, address(fee)), 90e18);
        assertEq(fee.balanceOf(address(protocol)), 90e18);
    }

    function test_borrow_liquidityExcludesLoans() public {
        _fund(weth, alice, 10_000e18);
        vm.startPrank(alice);
        protocol.deposit(address(weth), 10_000e18);
        protocol.borrow(address(usdc), 900_000e6);
        vm.expectRevert("Insufficient liquidity");
        protocol.borrow(address(usdc), 100_001e6);
        vm.stopPrank();
        vm.prank(lender);
        vm.expectRevert("Insufficient liquidity");
        protocol.withdraw(address(usdc), 100_001e6);
    }

    function test_addMarket_validatesRiskParameters() public {
        MockToken dai = new MockToken("Dai", "DAI", 18, 0);
        vm.expectRevert("Invalid collateral factor");
        protocol.addMarket(address(dai), address(usdcFeed), 8000, 8000, 0);
        vm.expectRevert("Invalid liquidation threshold");
        protocol.addMarket(address(dai), address(usdcFeed), 8000, 9600, 0);
    }

    /**
     * @dev The protocol must always hold the tokens that are not lent out, and rounding must
     *      never let a user take out more than they put in.
     */
    function testFuzz_accountingStaysSolvent(uint256 supplied, uint256 borrowed, uint256 repaid, uint256 time)
        public
    {
        supplied = bound(supplied, 1, 1_000_000e6);
        borrowed = bound(borrowed, 1, 15_000e6);
        repaid = bound(repaid, 1, borrowed);
        time = bound(time, 0, 3650 days);

        address bob = makeAddr("bob");
        _fund(usdc, bob, supplied);
        vm.prank(bob);
        protocol.deposit(address(usdc), supplied);
        assertLe(protocol.getUserDeposit(bob, address(usdc)), supplied);

        _openPosition(borrowed);
        skip(time);
        _refreshPrices();
        _fund(usdc, alice, 100_000e6);
        vm.startPrank(alice);
        protocol.repay(address(usdc), repaid);
        assertGe(usdc.balanceOf(address(protocol)), protocol.getAvailableLiquidity(address(usdc)));
        if (protocol.getUserDebt(alice, address(usdc)) > 0) protocol.repay(address(usdc), type(uint256).max);
        protocol.withdraw(address(weth), type(uint256).max);
        vm.stopPrank();

        assertGe(
            usdc.balanceOf(address(protocol)),
            protocol.getUserDeposit(bob, address(usdc)) + protocol.getUserDeposit(lender, address(usdc))
        );
        vm.prank(lender);
        protocol.withdraw(address(usdc), type(uint256).max);
        if (protocol.getUserDeposit(bob, address(usdc)) > 0) {
            vm.prank(bob);
            protocol.withdraw(address(usdc), type(uint256).max);
        }
    }
}
