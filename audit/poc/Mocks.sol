// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IERC20Min {
    function transfer(address to, uint256 v) external returns (bool);
    function balanceOf(address a) external view returns (uint256);
}

/// Simulates a DEX pair: `buy` pushes MM out of the pair to a buyer (what PancakePair.swap does).
contract MockPair {
    function buy(address token, address to, uint256 amount) external {
        IERC20Min(token).transfer(to, amount);
    }
}

contract MockPriceFeed {
    uint256 public price;

    constructor(uint256 p) {
        price = p;
    }

    function setPrice(uint256 p) external {
        price = p;
    }

    function getPoolPrice() external view returns (uint256) {
        return price;
    }
}
