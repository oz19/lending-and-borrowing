# Lending and Borrowing

A lending protocol where users deposit ERC20 tokens to earn interest and borrow other tokens against them. Positions are valued in USD with Chainlink price feeds, and unsafe positions can be liquidated by anyone.

This project is part of a blockchain course and is meant for learning, not for production use.

## Contracts

### `LendingProtocol.sol`

**Users**

| Function | Description |
|---|---|
| `deposit(token, amount)` | Deposits tokens, which earn interest and count as collateral. Requires prior approval. |
| `depositWithSignature(user, token, amount, sigData)` | Deposits for a user who signed the operation. Anyone can submit it and pay the gas. |
| `withdraw(token, amount)` | Withdraws tokens if the remaining collateral still covers the debt. |
| `borrow(token, amount)` | Borrows tokens up to the caller's borrow limit. |
| `repay(token, amount)` | Repays debt. Anything above the debt is not charged. |
| `liquidate(user, token, amount)` | Repays the debt of an unsafe position in exchange for its collateral plus 5%. |

Use `type(uint256).max` as the amount to withdraw a whole deposit or repay a whole debt.

**Views**

| Function | Description |
|---|---|
| `getUserDeposit(user, token)` | Deposit of a user, including interest. |
| `getUserDebt(user, token)` | Debt of a user, including interest. |
| `getCollateralizationRatio(user)` | How well the collateral covers the debt, in basis points. Below 10000 it can be liquidated. |
| `isLiquidatable(user)` | Whether a position can be liquidated. |
| `canBorrow(user, token, amount)` | Whether the user has enough collateral for a loan. |
| `canWithdraw(user, token, amount)` | Whether a withdrawal keeps the debt covered. |
| `getAvailableLiquidity(token)` | Tokens of a market that are not lent out. |
| `getSupplyRate(token)` | Yearly rate currently earned by depositors, in basis points. |
| `getPrice(token)` | USD price of a token, with 18 decimals. |

**Owner**

| Function | Description |
|---|---|
| `addMarket(token, priceFeed, collateralFactor, liquidationThreshold, borrowRate)` | Creates a market. |
| `updateMarket(token, priceFeed, collateralFactor, liquidationThreshold, borrowRate)` | Changes the configuration of a market. |
| `pause()` / `unpause()` | Stops or resumes deposits, withdrawals and borrows. Repayments and liquidations always work. |

### `IPriceFeed.sol`

Subset of the Chainlink `AggregatorV3Interface` used to read prices.

### `MockToken.sol`

ERC20 with configurable decimals, owner-controlled `mint` and public `burn`. Used in tests.

## Risk parameters

All percentages are in basis points (10000 = 100%). Each market has two limits:

- **`collateralFactor`**: how much can be borrowed against a deposit.
- **`liquidationThreshold`**: how much debt a deposit supports before it can be liquidated. It must be higher than the collateral factor, and at most 9523, so that the 5% liquidation bonus always fits in the collateral.

```
borrowLimit      = Σ depositValue × collateralFactor
liquidationLimit = Σ depositValue × liquidationThreshold
```

Example with 10 WETH at $2,000, a collateral factor of 75% and a liquidation threshold of 80%:

| WETH price | Collateral | Borrow limit | Liquidation limit | With a debt of $15,000 |
|---|---|---|---|---|
| $2,000 | $20,000 | $15,000 | $16,000 | Safe, but cannot borrow more |
| $1,800 | $18,000 | $13,500 | $14,400 | Can be liquidated |

At $1,800, a liquidator who repays the 15,000 USDC receives 8.75 WETH ($15,750), and the user keeps the other 1.25 WETH.

## Interest

Borrowers pay a fixed yearly rate per market, and all of it goes to that market's depositors:

```
interest   = totalBorrow × borrowRate × elapsed / 365 days
supplyRate = borrowRate × totalBorrow / totalSupply
```

Deposits and debts are stored as shares of the market. Interest increases the assets behind each share, so all balances grow without iterating over users:

```
userAssets = userShares × totalAssets / totalShares
```

The contract adds a small virtual amount to both totals, which prevents manipulating the share price of an empty market. Conversions always round in favour of the protocol.

## Lending flow

```
Lender                     LendingProtocol                    Borrower
 │                                │                               │
 │── deposit(USDC) ──────────────>│                               │
 │                                │<────────────── deposit(WETH) ─│
 │                                │<─────────────── borrow(USDC) ─│
 │                                │── check prices and limit      │
 │                                │── USDC ──────────────────────>│
 │                                │                               │
 │      ... interest accrues on the debt and the deposits ...     │
 │                                │                               │
 │                                │<──────────────── repay(USDC) ─│
 │                                │<───────────── withdraw(WETH) ─│
 │── withdraw(USDC) ─────────────>│                               │
 │<─ USDC + interest ─────────────│                               │
```

## Signed deposits

`depositWithSignature` takes an EIP-712 signature with the domain name `LendingProtocol`, version `1`, and this type:

```
Deposit(address user,address token,uint256 amount,uint256 nonce,uint256 deadline)
```

The nonce is `userNonces(user)`. The tokens come from the signer, who must have approved the protocol beforehand.

## Security notes

- **Reentrancy**: all functions that move tokens use `nonReentrant`.
- **Prices**: prices that are not positive or are older than 25 hours are rejected.
- **Signatures**: they are bound to the chain, the contract, a nonce and a deadline, so they cannot be reused.
- **Fee-on-transfer tokens**: only the amount received is credited.
- **Pause**: repayments and liquidations stay available, because interest keeps accruing.

Known limitations, kept for simplicity:

- **Trusted owner**: can change price feeds and risk parameters at any time, which can make positions liquidatable, and can pause withdrawals.
- **Bad debt**: if the collateral does not cover the debt, the loss is not shared among depositors, and the last ones to withdraw may not be paid.
- **Lent-out collateral**: a liquidation fails while the collateral it would seize is lent out.
- **Feed outages**: a stale feed blocks borrowing, liquidation and withdrawals for users with debt who hold or owe that token.
- **Fixed rates**: interest does not rise when liquidity runs low, so withdrawals may have to wait for repayments.
- **Rebasing tokens** are not supported.
- **Layer 2 networks**: the state of the sequencer is not checked.

## Usage

```shell
git submodule update --init --recursive
forge build
forge test
forge coverage
```
