// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title AuctionV2
 * @notice Second-price style auction with a separate reserve (minimum sale price) and bid increment.
 *         The winner pays `highestBindingBid` (reserve on a single bid, otherwise second-price logic).
 *         Outbid parties and the winner's excess use pull-payment withdrawals.
 */
contract AuctionV2 is ReentrancyGuard {
    enum AuctionState {
        Running,
        Ended,
        Canceled
    }

    address public immutable owner;
    uint256 public immutable reservePrice;
    uint256 public immutable bidIncrement;
    uint256 public immutable startTime;
    uint256 public immutable endTime;

    string public ipfsHash;

    AuctionState public auctionState;

    uint256 public highestBindingBid;
    address public highestBidder;
    uint256 public highestBid;

    mapping(address => uint256) public pendingWithdrawals;

    bool public ownerProceedsWithdrawn;

    event AuctionStarted(
        uint256 startTime,
        uint256 endTime,
        uint256 reservePrice,
        uint256 bidIncrement
    );
    event BidPlaced(address indexed bidder, uint256 amount, uint256 newHighestBindingBid);
    event AuctionCanceled();
    event AuctionEnded(address indexed winner, uint256 winningBindingBid, uint256 winningBidAmount);
    event Withdrawal(address indexed account, uint256 amount);

    error NotOwner();
    error InvalidDuration();
    error InvalidReservePrice();
    error InvalidBidIncrement();
    error InvalidState(AuctionState expected, AuctionState actual);
    error AuctionNotOpen();
    error OwnerCannotBid();
    error ZeroBid();
    error BidTooLow(uint256 required, uint256 sent);
    error CannotCancelAfterBids();
    error CannotCancelAfterEndTime();
    error AuctionStillOpen();
    error NothingToWithdraw();
    error OwnerProceedsAlreadyWithdrawn();
    error TransferFailed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier inState(AuctionState expected) {
        if (auctionState != expected) revert InvalidState(expected, auctionState);
        _;
    }

    /**
     * @param _ipfsHash Metadata URI (e.g. IPFS).
     * @param _durationSeconds Auction length from deployment; must be > 0.
     * @param _reservePrice Minimum selling price (wei); first bid must be at least this amount.
     * @param _bidIncrement Minimum raise above the current highest bid (wei).
     */
    constructor(
        string memory _ipfsHash,
        uint256 _durationSeconds,
        uint256 _reservePrice,
        uint256 _bidIncrement
    ) {
        if (_durationSeconds == 0) revert InvalidDuration();
        if (_reservePrice == 0) revert InvalidReservePrice();
        if (_bidIncrement == 0) revert InvalidBidIncrement();

        owner = msg.sender;
        ipfsHash = _ipfsHash;
        reservePrice = _reservePrice;
        bidIncrement = _bidIncrement;

        startTime = block.timestamp;
        endTime = startTime + _durationSeconds;

        auctionState = AuctionState.Running;

        emit AuctionStarted(startTime, endTime, _reservePrice, _bidIncrement);
    }

    /// @notice Place a bid while the auction is running and within the time window.
    function placeBid() external payable nonReentrant inState(AuctionState.Running) {
        if (block.timestamp < startTime || block.timestamp > endTime) {
            revert AuctionNotOpen();
        }
        if (msg.sender == owner) revert OwnerCannotBid();
        if (msg.value == 0) revert ZeroBid();

        address previousBidder = highestBidder;
        uint256 previousBid = highestBid;

        if (previousBidder == address(0)) {
            if (msg.value < reservePrice) {
                revert BidTooLow(reservePrice, msg.value);
            }

            highestBindingBid = reservePrice;
            highestBidder = msg.sender;
            highestBid = msg.value;
        } else {
            uint256 minimumBid = previousBid + bidIncrement;
            if (msg.value < minimumBid) {
                revert BidTooLow(minimumBid, msg.value);
            }

            pendingWithdrawals[previousBidder] += previousBid;
            highestBindingBid = _min(msg.value, previousBid + bidIncrement);
            highestBidder = msg.sender;
            highestBid = msg.value;
        }

        emit BidPlaced(msg.sender, msg.value, highestBindingBid);
    }

    /// @notice Finalize after `endTime`. Credits the winner's excess to `pendingWithdrawals`.
    function endAuction() external inState(AuctionState.Running) {
        if (block.timestamp <= endTime) revert AuctionStillOpen();

        auctionState = AuctionState.Ended;

        if (highestBidder != address(0)) {
            uint256 excess = highestBid - highestBindingBid;
            if (excess > 0) {
                pendingWithdrawals[highestBidder] += excess;
            }
            emit AuctionEnded(highestBidder, highestBindingBid, highestBid);
        } else {
            emit AuctionEnded(address(0), 0, 0);
        }
    }

    /// @notice Owner may cancel only while running, before any bid, and before `endTime`.
    function cancelAuction() external onlyOwner nonReentrant inState(AuctionState.Running) {
        if (highestBidder != address(0)) revert CannotCancelAfterBids();
        if (block.timestamp > endTime) revert CannotCancelAfterEndTime();
        auctionState = AuctionState.Canceled;
        emit AuctionCanceled();
    }

    /// @notice Pull full refunds for outbid bidders; winner pulls excess only after `endAuction`.
    function withdraw() external nonReentrant {
        uint256 amount = pendingWithdrawals[msg.sender];
        if (amount == 0) revert NothingToWithdraw();

        pendingWithdrawals[msg.sender] = 0;

        (bool success, ) = payable(msg.sender).call{value: amount}("");
        if (!success) revert TransferFailed();

        emit Withdrawal(msg.sender, amount);
    }

    /// @notice Owner collects the binding winning price once, after the auction has ended.
    function withdrawOwnerProceeds() external nonReentrant onlyOwner inState(AuctionState.Ended) {
        if (ownerProceedsWithdrawn) revert OwnerProceedsAlreadyWithdrawn();
        if (highestBidder == address(0)) revert NothingToWithdraw();

        uint256 amount = highestBindingBid;
        ownerProceedsWithdrawn = true;

        (bool success, ) = payable(owner).call{value: amount}("");
        if (!success) revert TransferFailed();

        emit Withdrawal(owner, amount);
    }

    function isOpenForBids() external view returns (bool) {
        return
            auctionState == AuctionState.Running &&
            block.timestamp >= startTime &&
            block.timestamp <= endTime;
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }
}
