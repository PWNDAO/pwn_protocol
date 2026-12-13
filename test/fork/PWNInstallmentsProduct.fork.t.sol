// SPDX-License-Identifier: GPL-3.0-only
pragma solidity 0.8.16;

import { IERC20 } from "MultiToken/MultiToken.sol";

import { IPWNProposalModule } from "pwn/core/loan/module/IPWNProposalModule.sol";
import { IPWNProduct } from "pwn/core/product/IPWNProduct.sol";

import { ChainlinkDenominations } from "test/helper/ChainlinkDenominations.sol";
import {
    DeploymentTest,
    PWNLoan,
    PWNInstallmentsProduct
} from "test/DeploymentTest.t.sol";


contract PWNInstallmentsProductForkTest is DeploymentTest {

    IERC20 constant WETH = IERC20(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2);
    IERC20 constant USDC = IERC20(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
    address constant aUSDC = 0x98C23E9d8f34FEFb1B7BD6a91B7FF122F4e16F5c;
    address constant aWETH = 0x4d5F47FA6A74757f35C14fD3a6Ef8E3C9BC514E8;
    address constant ETH_USD_FEED = 0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419;
    address constant USDC_USD_FEED = 0x8fFfFfd4AfB6115b954Bd326cbe7B4BA576818f6;

    uint256 constant CREDIT_AMOUNT = 100_000e6;

    PWNLoan.LenderSpec lenderSpec;
    PWNLoan.BorrowerSpec borrowerSpec;
    PWNInstallmentsProduct.Proposal proposal;

    address repayer = makeAddr("repayer");

    function setUp() public override virtual {
        vm.createSelectFork("mainnet");

        super.setUp();

        vm.startPrank(__e.protocolTimelock);
        __d.chainlinkFeedRegistry.proposeFeed(ChainlinkDenominations.ETH, ChainlinkDenominations.USD, ETH_USD_FEED);
        __d.chainlinkFeedRegistry.confirmFeed(ChainlinkDenominations.ETH, ChainlinkDenominations.USD, ETH_USD_FEED);
        __d.chainlinkFeedRegistry.proposeFeed(address(USDC), ChainlinkDenominations.USD, USDC_USD_FEED);
        __d.chainlinkFeedRegistry.confirmFeed(address(USDC), ChainlinkDenominations.USD, USDC_USD_FEED);
        vm.stopPrank();

        // USDC -> USD -> WETH
        proposal = PWNInstallmentsProduct.Proposal({
            collateralAddress: address(WETH),
            creditAddress: address(USDC),
            feedIntermediaryDenominations: new address[](1),
            feedInvertFlags: new bool[](2),
            loanToValue: 8000, // 80%
            interestAPR: 0,
            postponement: 120 days,
            duration: 730 days,
            minCreditAmount: 1,
            availableCreditLimit: 0,
            utilizedCreditId: 0,
            nonceSpace: 0,
            nonce: 0,
            expiration: block.timestamp + 7 days,
            proposerSpecHash: __d.loan.getLenderSpecHash(lenderSpec),
            isProposerLender: true,
            allowedAcceptor: address(0),
            loanContract: address(__d.loan)
        });
        proposal.feedIntermediaryDenominations[0] = ChainlinkDenominations.USD;
        proposal.feedInvertFlags[0] = false;
        proposal.feedInvertFlags[1] = true;

        vm.prank(aUSDC);
        USDC.transfer(lender, CREDIT_AMOUNT);
        vm.prank(aUSDC);
        USDC.transfer(repayer, 1_000e6);
        vm.prank(aWETH);
        WETH.transfer(borrower, 1000e18);

        vm.prank(lender);
        USDC.approve(address(__d.loan), type(uint256).max);
        vm.prank(borrower);
        WETH.approve(address(__d.loan), type(uint256).max);
        vm.prank(repayer);
        USDC.approve(address(__d.loan), type(uint256).max);
    }

    function _createLoan(uint24 apr) private returns (uint256 loanId) {
        proposal.interestAPR = apr;

        PWNLoan.ProposalSpec memory proposalSpec = PWNLoan.ProposalSpec({
            proposer: lender,
            product: IPWNProduct(__d.products.installments),
            proposalData: __d.products.installments.encodeProposalData(
                proposal, PWNInstallmentsProduct.AcceptorValues({ creditAmount: CREDIT_AMOUNT })
            ),
            proposalInclusionProof: new bytes32[](0),
            signature: ""
        });

        vm.prank(lender);
        __d.loan.makeProposalAcceptable(IPWNProposalModule(address(__d.products.installments)), proposalSpec.proposalData);

        vm.prank(borrower);
        loanId = __d.loan.create({
            proposalSpec: proposalSpec,
            lenderSpec: lenderSpec,
            borrowerSpec: borrowerSpec,
            extra: ""
        });
    }

    /**
     * @dev Compares the debt after `period` without any repayment with the debt plus repaid amount
     * after the same period with a minimal repayment every `interval` seconds.
     */
    function _assertSameInterest_whenRepaidFrequently(uint24 apr, uint256 interval, uint256 period) private {
        uint256 loanId = _createLoan(apr);
        uint256 start = block.timestamp;

        vm.warp(start + period);
        uint256 debtWithoutRepayments = __d.loan.getLOANDebt(loanId);
        assertGt(debtWithoutRepayments, CREDIT_AMOUNT); // interest accrued

        vm.warp(start);
        uint256 repayments;
        while (block.timestamp + interval <= start + period) {
            vm.warp(block.timestamp + interval);
            vm.prank(repayer);
            __d.loan.repay(loanId, 1);
            ++repayments;
        }
        vm.warp(start + period);
        uint256 debtAndRepaid = __d.loan.getLOANDebt(loanId) + repayments;

        // Every repayment updates the loan, and every update can round down by less than one unit
        assertLe(debtAndRepaid, debtWithoutRepayments);
        assertApproxEqAbs(debtAndRepaid, debtWithoutRepayments, repayments);
    }


    function test_shouldAccrueSameInterest_whenRepaidFrequently_lowAPR() external {
        // 2.5% APR accrues one basis point every 126,144 seconds
        _assertSameInterest_whenRepaidFrequently({ apr: 250, interval: 126_143, period: 30 days });
    }

    function test_shouldAccrueSameInterest_whenRepaidFrequently_highAPR() external {
        // 100% APR accrues one basis point every 3,153.6 seconds
        _assertSameInterest_whenRepaidFrequently({ apr: 10000, interval: 3_153, period: 7 days });
    }

}
