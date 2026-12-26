// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "src/IPriceFeed.sol";

/**
 * @title MockPriceFeed
 * @dev Price feed whose answer is set by tests.
 */
contract MockPriceFeed is IPriceFeed {
    uint8 public decimals;
    int256 public answer;
    uint256 public updatedAt;

    constructor(uint8 decimals_, int256 answer_) {
        decimals = decimals_;
        setPrice(answer_);
    }

    function setPrice(int256 answer_) public {
        answer = answer_;
        updatedAt = block.timestamp;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, updatedAt, updatedAt, 1);
    }
}
