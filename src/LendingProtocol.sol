// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import "lib/openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import "lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import "lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";
import "lib/openzeppelin-contracts/contracts/utils/Pausable.sol";
import "lib/openzeppelin-contracts/contracts/access/Ownable.sol";
import "lib/openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";
import "lib/openzeppelin-contracts/contracts/utils/cryptography/EIP712.sol";
import "lib/openzeppelin-contracts/contracts/utils/math/Math.sol";
import "./IPriceFeed.sol";


/**
 * @title LendingProtocol
 * @notice Lending protocol where users deposit tokens to earn interest and borrow other
 *         tokens against them.
 * @dev Deposits and debts are stored as shares of each market. Interest increases the assets
 *      behind the shares, so every balance grows without iterating over users. All the
 *      interest paid by borrowers goes to depositors. Conversions always round in favour of
 *      the protocol, and virtual shares prevent manipulating the price of an empty market.
 */
contract LendingProtocol is ReentrancyGuard, Ownable, Pausable, EIP712 {

    using SafeERC20 for IERC20;
    using Math for uint256;

    /**
     * @notice State and configuration of a token market.
     * @param priceFeed Chainlink feed with the USD price of the token.
     * @param decimals Decimals of the token.
     * @param isActive Whether the market exists.
     * @param totalSupply Assets owed to depositors, including interest.
     * @param totalSupplyShares Shares held by all depositors.
     * @param totalBorrow Assets owed by borrowers, including interest.
     * @param totalBorrowShares Shares held by all borrowers.
     * @param borrowRate Yearly borrow interest, in basis points.
     * @param collateralFactor Share of the deposit value that can be borrowed, in basis points.
     * @param liquidationThreshold Share of the deposit value above which debt can be liquidated, in basis points.
     * @param lastUpdateTime Timestamp of the last interest accrual.
     */
    struct Market {
        IPriceFeed priceFeed;
        uint8 decimals;
        bool isActive;
        uint256 totalSupply;
        uint256 totalSupplyShares;
        uint256 totalBorrow;
        uint256 totalBorrowShares;
        uint256 borrowRate;
        uint256 collateralFactor;
        uint256 liquidationThreshold;
        uint256 lastUpdateTime;
    }

    /**
     * @notice Signature authorizing a deposit.
     * @param nonce Current nonce of the signer.
     * @param deadline Last timestamp at which the signature is valid.
     * @param signature EIP-712 signature.
     */
    struct SignatureData {
        uint256 nonce;
        uint256 deadline;
        bytes signature;
    }

    /**
     * @notice Deposit shares by user and token. Use `getUserDeposit` for the token amount.
     */
    mapping(address => mapping(address => uint256)) public userSupplyShares;

    /**
     * @notice Debt shares by user and token. Use `getUserDebt` for the token amount.
     */
    mapping(address => mapping(address => uint256)) public userBorrowShares;

    /**
     * @notice Markets by token address. Totals do not include interest since `lastUpdateTime`.
     */
    mapping(address => Market) public markets;

    /**
     * @notice Next valid signature nonce of each user.
     */
    mapping(address => uint256) public userNonces;

    /**
     * @notice Tokens with a market.
     */
    address[] public supportedTokens;

    /**
     * @notice Bonus paid to liquidators, in basis points (5%).
     */
    uint256 public constant LIQUIDATION_PENALTY = 500;

    /**
     * @notice 100% in basis points.
     */
    uint256 public constant BASIS_POINTS = 10000;

    /**
     * @notice Highest yearly borrow rate allowed, in basis points (100%).
     */
    uint256 public constant MAX_BORROW_RATE = 10000;

    /**
     * @notice Maximum age of a price. Covers the 24 hour heartbeat of the slowest common feeds.
     */
    uint256 public constant MAX_PRICE_AGE = 25 hours;

    /**
     * @notice EIP-712 type hash of a signed deposit.
     */
    bytes32 public constant DEPOSIT_TYPEHASH =
        keccak256("Deposit(address user,address token,uint256 amount,uint256 nonce,uint256 deadline)");

    uint256 private constant VIRTUAL_SHARES = 1e6;
    uint256 private constant VIRTUAL_ASSETS = 1;

    /**
     * @notice Emitted when a market is created.
     * @param token Market token.
     * @param priceFeed Price feed of the token.
     * @param collateralFactor Collateral factor, in basis points.
     * @param liquidationThreshold Liquidation threshold, in basis points.
     */
    event MarketAdded(address indexed token, address priceFeed, uint256 collateralFactor, uint256 liquidationThreshold);

    /**
     * @notice Emitted when the configuration of a market changes.
     * @param token Market token.
     * @param priceFeed Price feed of the token.
     * @param collateralFactor Collateral factor, in basis points.
     * @param liquidationThreshold Liquidation threshold, in basis points.
     */
    event MarketUpdated(address indexed token, address priceFeed, uint256 collateralFactor, uint256 liquidationThreshold);

    /**
     * @notice Emitted when the borrow rate of a market is set.
     * @param token Market token.
     * @param borrowRate Yearly borrow rate, in basis points.
     */
    event RatesUpdated(address indexed token, uint256 borrowRate);

    /**
     * @notice Emitted when interest is added to a market.
     * @param token Market token.
     * @param interest Interest added to both debts and deposits.
     */
    event InterestAccrued(address indexed token, uint256 interest);

    /**
     * @notice Emitted when a user deposits.
     * @param user Owner of the deposit.
     * @param token Deposited token.
     * @param amount Amount received by the protocol.
     */
    event Deposit(address indexed user, address indexed token, uint256 amount);

    /**
     * @notice Emitted when a user withdraws.
     * @param user Owner of the deposit.
     * @param token Withdrawn token.
     * @param amount Amount withdrawn.
     */
    event Withdraw(address indexed user, address indexed token, uint256 amount);

    /**
     * @notice Emitted when a user borrows.
     * @param user Borrower.
     * @param token Borrowed token.
     * @param amount Amount borrowed.
     */
    event Borrow(address indexed user, address indexed token, uint256 amount);

    /**
     * @notice Emitted when a user repays debt.
     * @param user Borrower.
     * @param token Repaid token.
     * @param amount Amount repaid.
     */
    event Repay(address indexed user, address indexed token, uint256 amount);

    /**
     * @notice Emitted when a position is liquidated.
     * @param liquidator Address that repaid the debt.
     * @param user Liquidated borrower.
     * @param token Repaid token.
     * @param amount Amount repaid.
     * @param collateralToken Token seized.
     * @param collateralAmount Amount seized.
     */
    event Liquidate(
        address indexed liquidator,
        address indexed user,
        address indexed token,
        uint256 amount,
        address collateralToken,
        uint256 collateralAmount
    );

    /**
     * @notice Restricts a function to tokens with a market.
     * @param token Token address.
     */
    modifier marketIsActive(address token) {
        _requireActiveMarket(token);
        _;
    }

    /**
     * @notice Deploys the protocol without markets.
     */
    constructor() Ownable(msg.sender) EIP712("LendingProtocol", "1") {}

    /**
     * @notice Stops deposits, withdrawals and borrows. Owner only.
     * @dev Repayments and liquidations stay available, because interest keeps accruing.
     */
    function pause() external onlyOwner {
        _pause();
    }

    /**
     * @notice Resumes all operations. Owner only.
     */
    function unpause() external onlyOwner {
        _unpause();
    }

    /**
     * @notice Creates the market of a token. Owner only.
     * @param token Token address. Must implement `decimals()`.
     * @param priceFeed Chainlink USD price feed of the token.
     * @param collateralFactor Share of the deposit value that can be borrowed, in basis points.
     * @param liquidationThreshold Liquidation threshold, in basis points. Must be above the collateral factor.
     * @param borrowRate Yearly borrow rate, in basis points.
     */
    function addMarket(
        address token,
        address priceFeed,
        uint256 collateralFactor,
        uint256 liquidationThreshold,
        uint256 borrowRate
    ) external onlyOwner {
        require(token != address(0), "Invalid token address");
        require(!markets[token].isActive, "Market already exists");

        Market storage market = markets[token];
        market.decimals = IERC20Metadata(token).decimals();
        market.isActive = true;
        market.lastUpdateTime = block.timestamp;
        _configureMarket(market, priceFeed, collateralFactor, liquidationThreshold, borrowRate);

        supportedTokens.push(token);
        emit MarketAdded(token, priceFeed, collateralFactor, liquidationThreshold);
        emit RatesUpdated(token, borrowRate);
    }

    /**
     * @notice Changes the configuration of a market. Owner only.
     * @dev Lowering the liquidation threshold can make existing positions liquidatable.
     * @param token Market token.
     * @param priceFeed New price feed.
     * @param collateralFactor New collateral factor, in basis points.
     * @param liquidationThreshold New liquidation threshold, in basis points.
     * @param borrowRate New yearly borrow rate, in basis points. Applies from now on.
     */
    function updateMarket(
        address token,
        address priceFeed,
        uint256 collateralFactor,
        uint256 liquidationThreshold,
        uint256 borrowRate
    ) external onlyOwner marketIsActive(token) {
        _accrueInterest(token);
        _configureMarket(markets[token], priceFeed, collateralFactor, liquidationThreshold, borrowRate);

        emit MarketUpdated(token, priceFeed, collateralFactor, liquidationThreshold);
        emit RatesUpdated(token, borrowRate);
    }

    /**
     * @notice Deposits tokens, which earn interest and count as collateral.
     * @param token Token to deposit.
     * @param amount Amount to deposit. The caller must approve it first.
     */
    function deposit(address token, uint256 amount) external nonReentrant whenNotPaused marketIsActive(token) {
        _deposit(msg.sender, token, amount);
    }

    /**
     * @notice Deposits tokens on behalf of a user who signed the operation off-chain.
     * @dev Anyone can submit it and pay the gas. Tokens come from the signer, who must have
     *      approved this contract.
     * @param user Signer and owner of the deposit.
     * @param token Token to deposit.
     * @param amount Amount to deposit.
     * @param sigData Nonce, deadline and EIP-712 signature.
     */
    function depositWithSignature(
        address user,
        address token,
        uint256 amount,
        SignatureData calldata sigData
    ) external nonReentrant whenNotPaused marketIsActive(token) {
        require(block.timestamp <= sigData.deadline, "Signature expired");
        require(sigData.nonce == userNonces[user], "Invalid nonce");

        bytes32 structHash = keccak256(
            abi.encode(DEPOSIT_TYPEHASH, user, token, amount, sigData.nonce, sigData.deadline)
        );
        require(ECDSA.recover(_hashTypedDataV4(structHash), sigData.signature) == user, "Invalid signature");

        userNonces[user]++;
        _deposit(user, token, amount);
    }

    /**
     * @notice Withdraws deposited tokens and their interest.
     * @param token Token to withdraw.
     * @param amount Amount to withdraw, or `type(uint256).max` for the whole deposit.
     */
    function withdraw(address token, uint256 amount) external nonReentrant whenNotPaused marketIsActive(token) {
        _accrueInterest(token);

        uint256 deposited = getUserDeposit(msg.sender, token);
        if (amount == type(uint256).max) amount = deposited;
        require(amount > 0, "Amount must be greater than zero");
        require(deposited >= amount, "Not enough balance");
        require(canWithdraw(msg.sender, token, amount), "User would make the position unsafe");

        _removeDeposit(msg.sender, token, amount, deposited);
        IERC20(token).safeTransfer(msg.sender, amount);

        emit Withdraw(msg.sender, token, amount);
    }

    /**
     * @notice Borrows tokens against the caller's deposits.
     * @param token Token to borrow.
     * @param amount Amount to borrow.
     */
    function borrow(address token, uint256 amount) external nonReentrant whenNotPaused marketIsActive(token) {
        require(amount > 0, "Amount must be greater than zero");
        _accrueInterest(token);
        require(getAvailableLiquidity(token) >= amount, "Insufficient liquidity");
        require(canBorrow(msg.sender, token, amount), "Borrow would exceed collateral limit");

        Market storage market = markets[token];
        uint256 shares = _toShares(amount, market.totalBorrow, market.totalBorrowShares, Math.Rounding.Ceil);
        userBorrowShares[msg.sender][token] += shares;
        market.totalBorrowShares += shares;
        market.totalBorrow += amount;

        IERC20(token).safeTransfer(msg.sender, amount);

        emit Borrow(msg.sender, token, amount);
    }

    /**
     * @notice Repays the caller's debt. Available while paused.
     * @param token Token to repay.
     * @param amount Amount to repay. Anything above the debt is not charged.
     */
    function repay(address token, uint256 amount) external nonReentrant marketIsActive(token) {
        require(amount > 0, "Amount must be greater than zero");
        _accrueInterest(token);

        uint256 debt = getUserDebt(msg.sender, token);
        require(debt > 0, "No debt to repay");

        uint256 received = _pullTokens(token, msg.sender, Math.min(amount, debt));
        _removeDebt(msg.sender, token, received, debt);

        emit Repay(msg.sender, token, received);
    }

    /**
     * @notice Repays the debt of an unsafe position in exchange for its collateral plus a bonus.
     *         Available while paused.
     * @dev Seizes the most valuable collateral of the user. If it does not cover the amount and
     *      its bonus, only the part it covers is charged, and the call can be repeated for the rest.
     * @param user Borrower to liquidate.
     * @param token Debt token to repay.
     * @param amount Maximum amount to repay.
     */
    function liquidate(address user, address token, uint256 amount) external nonReentrant marketIsActive(token) {
        require(amount > 0, "Amount must be greater than zero");
        _accrueInterest(token);

        uint256 debt = getUserDebt(user, token);
        require(debt > 0, "No debt to liquidate");
        require(isLiquidatable(user), "Position is not liquidatable");

        address collateralToken = _findBestCollateral(user);
        require(collateralToken != address(0), "No collateral to seize");
        _accrueInterest(collateralToken);

        uint256 collateral = getUserDeposit(user, collateralToken);
        uint256 coveredAmount = _convert(
            collateralToken,
            token,
            collateral.mulDiv(BASIS_POINTS, BASIS_POINTS + LIQUIDATION_PENALTY),
            Math.Rounding.Ceil
        );

        uint256 repaid = _pullTokens(token, msg.sender, Math.min(Math.min(amount, debt), coveredAmount));
        _removeDebt(user, token, repaid, debt);

        // If the whole collateral was paid for, take it all so no dust is left behind
        uint256 seized = repaid == coveredAmount ? collateral : Math.min(collateral, _convert(
            token,
            collateralToken,
            repaid.mulDiv(BASIS_POINTS + LIQUIDATION_PENALTY, BASIS_POINTS),
            Math.Rounding.Floor
        ));
        _removeDeposit(user, collateralToken, seized, collateral);
        IERC20(collateralToken).safeTransfer(msg.sender, seized);

        emit Liquidate(msg.sender, user, token, repaid, collateralToken, seized);
    }

    /**
     * @notice Returns the deposit of a user, including interest up to now.
     * @param user User address.
     * @param token Token address.
     * @return Amount of tokens.
     */
    function getUserDeposit(address user, address token) public view returns (uint256) {
        (uint256 totalSupply,,) = _accruedTotals(token);
        return _toAssets(
            userSupplyShares[user][token], totalSupply, markets[token].totalSupplyShares, Math.Rounding.Floor
        );
    }

    /**
     * @notice Returns the debt of a user, including interest up to now.
     * @param user User address.
     * @param token Token address.
     * @return Amount of tokens.
     */
    function getUserDebt(address user, address token) public view returns (uint256) {
        (, uint256 totalBorrow,) = _accruedTotals(token);
        return _toAssets(
            userBorrowShares[user][token], totalBorrow, markets[token].totalBorrowShares, Math.Rounding.Ceil
        );
    }

    /**
     * @notice Returns the tokens of a market that are not lent out.
     * @param token Token address.
     * @return Amount available to withdraw or borrow.
     */
    function getAvailableLiquidity(address token) public view returns (uint256) {
        return markets[token].totalSupply - markets[token].totalBorrow;
    }

    /**
     * @notice Returns the yearly rate currently earned by depositors.
     * @dev Derived from the interest paid by borrowers, so it is never higher than what is collected.
     * @param token Token address.
     * @return Yearly rate, in basis points.
     */
    function getSupplyRate(address token) external view returns (uint256) {
        (uint256 totalSupply, uint256 totalBorrow,) = _accruedTotals(token);
        if (totalSupply == 0) return 0;
        return markets[token].borrowRate.mulDiv(totalBorrow, totalSupply);
    }

    /**
     * @notice Returns the USD price of a token.
     * @dev Reverts if the price is not positive or is older than `MAX_PRICE_AGE`.
     * @param token Token address.
     * @return Price of one whole token, with 18 decimals.
     */
    function getPrice(address token) public view marketIsActive(token) returns (uint256) {
        return _readPrice(markets[token].priceFeed);
    }

    /**
     * @notice Checks whether a withdrawal keeps the debt within the borrow limit.
     * @param user User address.
     * @param token Token to withdraw.
     * @param amount Amount to withdraw.
     * @return True if the withdrawal is safe.
     */
    function canWithdraw(address user, address token, uint256 amount) public view returns (bool) {
        if (amount > getUserDeposit(user, token)) return false;
        if (!_hasDebt(user)) return true;
        (uint256 borrowLimit,, uint256 debtValue) = _getAccountValues(user, token, amount);
        return borrowLimit >= debtValue;
    }

    /**
     * @notice Checks whether a user has enough collateral to borrow an amount.
     * @param user User address.
     * @param token Token to borrow.
     * @param amount Amount to borrow.
     * @return True if the borrow is within the limit.
     */
    function canBorrow(address user, address token, uint256 amount) public view returns (bool) {
        (uint256 borrowLimit,, uint256 debtValue) = _getAccountValues(user, address(0), 0);
        return borrowLimit >= debtValue + _toValue(token, amount, Math.Rounding.Ceil);
    }

    /**
     * @notice Returns how well the collateral of a user covers its debt.
     * @dev Collateral is weighted by the liquidation threshold of each market.
     * @param user User address.
     * @return Ratio in basis points. Below 10000 the position can be liquidated.
     */
    function getCollateralizationRatio(address user) public view returns (uint256) {
        if (!_hasDebt(user)) return type(uint256).max;
        (, uint256 liquidationLimit, uint256 debtValue) = _getAccountValues(user, address(0), 0);
        return liquidationLimit.mulDiv(BASIS_POINTS, debtValue);
    }

    /**
     * @notice Checks whether a position can be liquidated.
     * @param user User address.
     * @return True if the debt exceeds the liquidation limit.
     */
    function isLiquidatable(address user) public view returns (bool) {
        return getCollateralizationRatio(user) < BASIS_POINTS;
    }

    /**
     * @dev Reverts if the token has no market. Kept out of the modifier to reduce bytecode size.
     */
    function _requireActiveMarket(address token) internal view {
        require(markets[token].isActive, "Market is not active");
    }

    /**
     * @dev Validates and stores the configuration of a market.
     *      The threshold plus the liquidation bonus must fit in 100%, so a position can be fully
     *      liquidated when it first becomes unsafe.
     */
    function _configureMarket(
        Market storage market,
        address priceFeed,
        uint256 collateralFactor,
        uint256 liquidationThreshold,
        uint256 borrowRate
    ) internal {
        require(priceFeed != address(0), "Invalid price feed address");
        require(collateralFactor < liquidationThreshold, "Invalid collateral factor");
        require(
            liquidationThreshold * (BASIS_POINTS + LIQUIDATION_PENALTY) <= BASIS_POINTS * BASIS_POINTS,
            "Invalid liquidation threshold"
        );
        require(borrowRate <= MAX_BORROW_RATE, "Invalid borrow rate");
        _readPrice(IPriceFeed(priceFeed));

        market.priceFeed = IPriceFeed(priceFeed);
        market.collateralFactor = collateralFactor;
        market.liquidationThreshold = liquidationThreshold;
        market.borrowRate = borrowRate;
    }

    /**
     * @dev Pulls tokens from a user and credits the amount actually received.
     */
    function _deposit(address user, address token, uint256 amount) internal {
        require(amount > 0, "Amount must be greater than zero");
        _accrueInterest(token);

        uint256 received = _pullTokens(token, user, amount);

        Market storage market = markets[token];
        uint256 shares = _toShares(received, market.totalSupply, market.totalSupplyShares, Math.Rounding.Floor);
        userSupplyShares[user][token] += shares;
        market.totalSupplyShares += shares;
        market.totalSupply += received;

        emit Deposit(user, token, received);
    }

    /**
     * @dev Transfers tokens in and returns the amount received, which is lower than requested
     *      for tokens that charge a fee on transfer.
     */
    function _pullTokens(address token, address from, uint256 amount) internal returns (uint256) {
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(from, address(this), amount);
        return IERC20(token).balanceOf(address(this)) - balanceBefore;
    }

    /**
     * @dev Removes assets from a deposit. `deposited` is its current value, with interest accrued.
     */
    function _removeDeposit(address user, address token, uint256 amount, uint256 deposited) internal {
        require(getAvailableLiquidity(token) >= amount, "Insufficient liquidity");

        Market storage market = markets[token];
        uint256 shares = amount == deposited
            ? userSupplyShares[user][token]
            : _toShares(amount, market.totalSupply, market.totalSupplyShares, Math.Rounding.Ceil);
        userSupplyShares[user][token] -= shares;
        market.totalSupplyShares -= shares;
        market.totalSupply -= amount;
    }

    /**
     * @dev Removes assets from a debt. `debt` is its current value, with interest accrued.
     *      Debts round up, so the last repayment can exceed the total by one unit.
     */
    function _removeDebt(address user, address token, uint256 amount, uint256 debt) internal {
        Market storage market = markets[token];
        uint256 shares = amount == debt
            ? userBorrowShares[user][token]
            : _toShares(amount, market.totalBorrow, market.totalBorrowShares, Math.Rounding.Floor);
        userBorrowShares[user][token] -= shares;
        market.totalBorrowShares -= shares;
        market.totalBorrow -= Math.min(amount, market.totalBorrow);
    }

    /**
     * @dev Adds the interest since the last update to both the debts and the deposits of a market.
     */
    function _accrueInterest(address token) internal {
        (uint256 totalSupply, uint256 totalBorrow, uint256 interest) = _accruedTotals(token);

        Market storage market = markets[token];
        market.totalSupply = totalSupply;
        market.totalBorrow = totalBorrow;
        market.lastUpdateTime = block.timestamp;

        if (interest > 0) emit InterestAccrued(token, interest);
    }

    /**
     * @dev Returns the totals of a market with the interest up to now. Interest is simple
     *      between updates and compounds on each of them.
     */
    function _accruedTotals(address token)
        internal
        view
        returns (uint256 totalSupply, uint256 totalBorrow, uint256 interest)
    {
        Market storage market = markets[token];
        uint256 elapsed = block.timestamp - market.lastUpdateTime;
        interest = market.totalBorrow.mulDiv(market.borrowRate * elapsed, BASIS_POINTS * 365 days);
        totalSupply = market.totalSupply + interest;
        totalBorrow = market.totalBorrow + interest;
    }

    /**
     * @dev Returns whether a user has debt in any market. Does not depend on price feeds.
     */
    function _hasDebt(address user) internal view returns (bool) {
        for (uint256 i = 0; i < supportedTokens.length; i++) {
            if (userBorrowShares[user][supportedTokens[i]] > 0) return true;
        }
        return false;
    }

    /**
     * @dev Returns the USD limits and debt of a user, as if `withdrawAmount` of `withdrawToken`
     *      had been withdrawn. Only reads the prices of tokens the user holds or owes.
     */
    function _getAccountValues(address user, address withdrawToken, uint256 withdrawAmount)
        internal
        view
        returns (uint256 borrowLimit, uint256 liquidationLimit, uint256 debtValue)
    {
        for (uint256 i = 0; i < supportedTokens.length; i++) {
            address token = supportedTokens[i];
            uint256 deposited = getUserDeposit(user, token);
            if (token == withdrawToken) deposited -= withdrawAmount;
            uint256 debt = getUserDebt(user, token);

            if (deposited > 0) {
                uint256 value = _toValue(token, deposited, Math.Rounding.Floor);
                borrowLimit += value.mulDiv(markets[token].collateralFactor, BASIS_POINTS);
                liquidationLimit += value.mulDiv(markets[token].liquidationThreshold, BASIS_POINTS);
            }
            if (debt > 0) debtValue += _toValue(token, debt, Math.Rounding.Ceil);
        }
    }

    /**
     * @dev Returns the deposit of a user with the highest USD value, or the zero address if none.
     */
    function _findBestCollateral(address user) internal view returns (address bestToken) {
        uint256 bestValue = 0;
        for (uint256 i = 0; i < supportedTokens.length; i++) {
            address token = supportedTokens[i];
            uint256 deposited = getUserDeposit(user, token);
            if (deposited > 0) {
                uint256 value = _toValue(token, deposited, Math.Rounding.Floor);
                if (value > bestValue) {
                    bestValue = value;
                    bestToken = token;
                }
            }
        }
    }

    /**
     * @dev Returns the USD value of a token amount, with 18 decimals.
     */
    function _toValue(address token, uint256 amount, Math.Rounding rounding) internal view returns (uint256) {
        return amount.mulDiv(getPrice(token), 10 ** markets[token].decimals, rounding);
    }

    /**
     * @dev Converts an amount of one token to the amount of another with the same USD value.
     */
    function _convert(address from, address to, uint256 amount, Math.Rounding rounding)
        internal
        view
        returns (uint256)
    {
        return _toValue(from, amount, rounding).mulDiv(10 ** markets[to].decimals, getPrice(to), rounding);
    }

    /**
     * @dev Reads a price feed, validates it and scales the price to 18 decimals.
     */
    function _readPrice(IPriceFeed priceFeed) internal view returns (uint256) {
        (, int256 answer,, uint256 updatedAt,) = priceFeed.latestRoundData();
        require(answer > 0, "Invalid price");
        require(block.timestamp - updatedAt <= MAX_PRICE_AGE, "Stale price");
        return uint256(answer).mulDiv(1e18, 10 ** priceFeed.decimals());
    }

    /**
     * @dev Converts assets to shares of a market side.
     */
    function _toShares(uint256 assets, uint256 totalAssets, uint256 totalShares, Math.Rounding rounding)
        internal
        pure
        returns (uint256)
    {
        return assets.mulDiv(totalShares + VIRTUAL_SHARES, totalAssets + VIRTUAL_ASSETS, rounding);
    }

    /**
     * @dev Converts shares of a market side to assets.
     */
    function _toAssets(uint256 shares, uint256 totalAssets, uint256 totalShares, Math.Rounding rounding)
        internal
        pure
        returns (uint256)
    {
        return shares.mulDiv(totalAssets + VIRTUAL_ASSETS, totalShares + VIRTUAL_SHARES, rounding);
    }

}
