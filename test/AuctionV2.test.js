import { expect } from "chai";
import { loadFixture, time } from "@nomicfoundation/hardhat-network-helpers";
import hre from "hardhat";

const { ethers } = hre;

describe("AuctionV2", function () {
  const IPFS_HASH = "ipfs://auction-metadata";
  const DURATION_SECONDS = 3600n;
  const RESERVE_PRICE = ethers.parseEther("0.05");
  const BID_INCREMENT = ethers.parseEther("0.01");
  const ONE_ETH = ethers.parseEther("1");
  const BID_1_01_ETH = ethers.parseEther("1.01");
  const BID_0_06_ETH = ethers.parseEther("0.06");

  async function deployAuctionFixture() {
    const [owner, bidderA, bidderB] = await ethers.getSigners();
    const AuctionV2 = await ethers.getContractFactory("AuctionV2");
    const auction = await AuctionV2.deploy(
      IPFS_HASH,
      DURATION_SECONDS,
      RESERVE_PRICE,
      BID_INCREMENT
    );

    return { auction, owner, bidderA, bidderB };
  }

  async function deployWithFirstBidFixture() {
    const base = await deployAuctionFixture();
    await base.auction.connect(base.bidderA).placeBid({ value: ONE_ETH });
    return base;
  }

  async function deployWithTwoBidsFixture() {
    const base = await deployWithFirstBidFixture();
    await base.auction.connect(base.bidderB).placeBid({ value: BID_1_01_ETH });
    return base;
  }

  it("1. owner deploys with reservePrice 0.05 ETH and bidIncrement 0.01 ETH", async function () {
    const { auction, owner } = await loadFixture(deployAuctionFixture);

    expect(await auction.owner()).to.equal(owner.address);
    expect(await auction.reservePrice()).to.equal(RESERVE_PRICE);
    expect(await auction.bidIncrement()).to.equal(BID_INCREMENT);
  });

  it("2. owner cannot placeBid", async function () {
    const { auction, owner } = await loadFixture(deployAuctionFixture);

    await expect(
      auction.connect(owner).placeBid({ value: RESERVE_PRICE })
    ).to.be.revertedWithCustomError(auction, "OwnerCannotBid");
  });

  it("3. first bidder can bid 1 ETH", async function () {
    const { auction, bidderA } = await loadFixture(deployAuctionFixture);

    await expect(auction.connect(bidderA).placeBid({ value: ONE_ETH })).to.not
      .be.reverted;
  });

  it("4. after first bid: highestBid, highestBindingBid, and highestBidder are correct", async function () {
    const { auction, bidderA } = await loadFixture(deployWithFirstBidFixture);

    expect(await auction.highestBid()).to.equal(ONE_ETH);
    expect(await auction.highestBindingBid()).to.equal(RESERVE_PRICE);
    expect(await auction.highestBidder()).to.equal(bidderA.address);
  });

  it("5. second bidder cannot bid 0.06 ETH (minimum is 1.01 ETH)", async function () {
    const { auction, bidderB } = await loadFixture(deployWithFirstBidFixture);

    await expect(
      auction.connect(bidderB).placeBid({ value: BID_0_06_ETH })
    ).to.be.revertedWithCustomError(auction, "BidTooLow");
  });

  it("6. second bidder can bid 1.01 ETH", async function () {
    const { auction, bidderB } = await loadFixture(deployWithFirstBidFixture);

    await expect(
      auction.connect(bidderB).placeBid({ value: BID_1_01_ETH })
    ).to.not.be.reverted;
  });

  it("7. previous bidder pendingWithdrawals becomes 1 ETH", async function () {
    const { auction, bidderA } = await loadFixture(deployWithTwoBidsFixture);

    expect(await auction.pendingWithdrawals(bidderA.address)).to.equal(ONE_ETH);
  });

  it("8. after endTime, endAuction works", async function () {
    const { auction } = await loadFixture(deployWithTwoBidsFixture);
    const endTime = await auction.endTime();

    await time.increaseTo(endTime + 1n);

    await expect(auction.endAuction()).to.not.be.reverted;
    expect(await auction.auctionState()).to.equal(1); // AuctionState.Ended
  });

  it("9. owner can withdrawOwnerProceeds only once", async function () {
    const { auction, owner } = await loadFixture(deployWithTwoBidsFixture);
    const endTime = await auction.endTime();

    await time.increaseTo(endTime + 1n);
    await auction.endAuction();

    const ownerBalanceBefore = await ethers.provider.getBalance(owner.address);

    await expect(auction.connect(owner).withdrawOwnerProceeds()).to.not.be
      .reverted;

    const ownerBalanceAfter = await ethers.provider.getBalance(owner.address);
    expect(ownerBalanceAfter).to.be.gt(ownerBalanceBefore);

    await expect(
      auction.connect(owner).withdrawOwnerProceeds()
    ).to.be.revertedWithCustomError(auction, "OwnerProceedsAlreadyWithdrawn");
  });

  it("10. losing bidder can withdraw full amount", async function () {
    const { auction, bidderA } = await loadFixture(deployWithTwoBidsFixture);
    const endTime = await auction.endTime();

    await time.increaseTo(endTime + 1n);
    await auction.endAuction();

    const balanceBefore = await ethers.provider.getBalance(bidderA.address);

    await expect(auction.connect(bidderA).withdraw()).to.not.be.reverted;

    const balanceAfter = await ethers.provider.getBalance(bidderA.address);
    expect(balanceAfter).to.be.gt(balanceBefore);
    expect(await auction.pendingWithdrawals(bidderA.address)).to.equal(0n);
  });

  it("11. winner can withdraw only excess", async function () {
    const { auction, bidderB } = await loadFixture(deployWithTwoBidsFixture);
    const endTime = await auction.endTime();

    await time.increaseTo(endTime + 1n);
    await auction.endAuction();

    expect(await auction.pendingWithdrawals(bidderB.address)).to.equal(0n);

    await expect(auction.connect(bidderB).withdraw()).to.be.revertedWithCustomError(
      auction,
      "NothingToWithdraw"
    );
  });

  it("12. cannot bid after auction ended", async function () {
    const { auction, bidderA } = await loadFixture(deployWithTwoBidsFixture);
    const endTime = await auction.endTime();

    await time.increaseTo(endTime + 1n);
    await auction.endAuction();

    await expect(
      auction.connect(bidderA).placeBid({ value: ethers.parseEther("2") })
    ).to.be.revertedWithCustomError(auction, "InvalidState");
  });

  it("13. cannot cancel after bids exist", async function () {
    const { auction, owner } = await loadFixture(deployWithFirstBidFixture);

    await expect(auction.connect(owner).cancelAuction()).to.be.revertedWithCustomError(
      auction,
      "CannotCancelAfterBids"
    );
  });
});
