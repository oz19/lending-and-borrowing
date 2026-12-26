// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

/**
 * @title IPriceFeed
 * @notice Subset of the Chainlink AggregatorV3 interface used to read USD prices.
 */
interface IPriceFeed {

    /**
     * @notice Returns the number of decimals of the price.
     * @return Number of decimals.
     */
    function decimals() external view returns (uint8);

    /**
     * @notice Returns the latest price reported by the feed.
     * @return roundId Round identifier.
     * @return answer Price, with `decimals()` decimals.
     * @return startedAt Timestamp at which the round started.
     * @return updatedAt Timestamp of the last price update.
     * @return answeredInRound Deprecated by Chainlink.
     */
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}
