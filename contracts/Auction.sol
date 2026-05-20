// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title Auction
 * @notice Second-price style binding bid: the winner pays `highestBindingBid`,
 *         not necessarily their full bid. Outbid users pull their deposits back.
 */
contract Auction is ReentrancyGuard {
    enum AuctionState {
        Created,
        Running,
        Ended,
        Canceled
    }

    address public immutable owner;
    uint256 public immutable bidIncrement;

    uint256 public immutable startTime;
    uint256 public immutable endTime;

    string public ipfsHash;

    AuctionState public auctionState;

    /// @notice Current minimum acceptable next bid (binding price floor for the next bidder).
    uint256 public highestBindingBid;

    address public highestBidder;
    uint256 public highestBid;

    /// @notice Pull-payment balances (wei). Cleared on successful withdraw.
    mapping(address => uint256) public pendingWithdrawals;

    bool public ownerProceedsWithdrawn;

    event AuctionStarted(uint256 startTime, uint256 endTime, uint256 minBid, uint256 bidIncrement);
    event BidPlaced(address indexed bidder, uint256 amount, uint256 newHighestBindingBid);
    event AuctionCanceled();
    event AuctionEnded(address indexed winner, uint256 winningBindingBid, uint256 winningBidAmount);
    event Withdrawal(address indexed account, uint256 amount);

    error NotOwner();
    error InvalidDuration();
    error InvalidBidIncrement();
    error InvalidState(AuctionState expected, AuctionState actual);
    error AuctionNotOpen();
    error OwnerCannotBid();
    error ZeroBid();
    error BidTooLow(uint256 required, uint256 sent);
    error CannotCancel();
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
     * @param durationSeconds Auction length from deployment time; must be > 0.
     * @param minBid Initial binding bid (reserve); first bid must be at least minBid + bidIncrement.
     * @param _bidIncrement Minimum raise above current binding bid.
     * @param _ipfsHash Optional metadata (e.g. IPFS CID).
     */
    constructor(
        uint256 durationSeconds,
        uint256 minBid,
        uint256 _bidIncrement,
        string memory _ipfsHash
    ) {
        if (durationSeconds == 0) revert InvalidDuration();
        if (_bidIncrement == 0) revert InvalidBidIncrement();

        owner = msg.sender;
        bidIncrement = _bidIncrement;
        highestBindingBid = minBid;
        ipfsHash = _ipfsHash;

        startTime = block.timestamp;
        endTime = startTime + durationSeconds;

        auctionState = AuctionState.Running;

        emit AuctionStarted(startTime, endTime, minBid, _bidIncrement);
    }

    /// @notice Place a bid. Outbid highest bidder is credited for pull withdrawal.
    function bid() external payable nonReentrant inState(AuctionState.Running) {
        if (block.timestamp < startTime || block.timestamp > endTime) {
            revert AuctionNotOpen();
        }
        if (msg.sender == owner) revert OwnerCannotBid();
        if (msg.value == 0) revert ZeroBid();

        uint256 minimumBid = highestBindingBid + bidIncrement;
        if (msg.value < minimumBid) {
            revert BidTooLow(minimumBid, msg.value);
        }

        address previousBidder = highestBidder;
        uint256 previousBid = highestBid;

        if (previousBidder != address(0)) {
            pendingWithdrawals[previousBidder] += previousBid;
            highestBindingBid = previousBid;
        }

        highestBidder = msg.sender;
        highestBid = msg.value;

        emit BidPlaced(msg.sender, msg.value, highestBindingBid);
    }

    /// @notice Owner may cancel only before any bidder has participated.
    function cancelAuction() external onlyOwner inState(AuctionState.Running) {
        if (highestBidder != address(0)) revert CannotCancel();
        auctionState = AuctionState.Canceled;
        emit AuctionCanceled();
    }

    /// @notice Finalize after `endTime`. Sets winner excess and owner proceeds for pull withdrawal.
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
            emit AuctionEnded(address(0), highestBindingBid, 0);
        }
    }

    /// @notice Withdraw owner proceeds (binding winning price) once, after the auction has ended.
    function withdrawOwnerProceeds() external nonReentrant onlyOwner inState(AuctionState.Ended) {
        if (ownerProceedsWithdrawn) revert OwnerProceedsAlreadyWithdrawn();
        if (highestBidder == address(0)) revert NothingToWithdraw();

        uint256 amount = highestBindingBid;
        ownerProceedsWithdrawn = true;

        emit Withdrawal(owner, amount);

        (bool success, ) = payable(owner).call{value: amount}("");
        if (!success) revert TransferFailed();
    }

    /// @notice Pull credited refunds (outbid bidders anytime; winner excess after `endAuction`).
    function withdraw() external nonReentrant {
        uint256 amount = pendingWithdrawals[msg.sender];
        if (amount == 0) revert NothingToWithdraw();

        pendingWithdrawals[msg.sender] = 0;

        emit Withdrawal(msg.sender, amount);

        (bool success, ) = payable(msg.sender).call{value: amount}("");
        if (!success) revert TransferFailed();
    }

    /// @notice Whether the auction is open for bids (view helper for Remix / frontends).
    function isOpenForBids() external view returns (bool) {
        return
            auctionState == AuctionState.Running &&
            block.timestamp >= startTime &&
            block.timestamp <= endTime;
    }
}
