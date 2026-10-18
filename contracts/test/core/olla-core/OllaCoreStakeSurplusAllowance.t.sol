// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.27;

import { Test, Vm } from "@forge-std/Test.sol";

import { ERC1967Proxy } from "@oz/proxy/ERC1967/ERC1967Proxy.sol";
import { IERC20 } from "@oz/token/ERC20/IERC20.sol";

import { OllaCore } from "src/core/OllaCore.sol";
import { IOllaCore } from "src/core/interfaces/IOllaCore.sol";
import { OllaVault } from "src/vault/OllaVault.sol";
import { StAztec } from "src/vault/StAztec.sol";
import { MockAztec } from "src/staking/mocks/MockAztec.sol";
import { MockRewardsAccumulator } from "src/core/mocks/MockRewardsAccumulator.sol";
import { MockSafetyModule } from "src/safetymodule/mocks/MockSafetyModule.sol";

import { MockOllaGovernance } from "test/mocks/MockOllaGovernance.sol";
import { StakeAllowanceLeakStakingManager } from "test/mocks/StakeAllowanceLeakStakingManager.sol";

/// @title OllaCoreStakeSurplusAllowanceTest
/// @notice Asserts that `OllaCore._stakeSurplus` does not leave a residual ERC-20 allowance
///         from Core to the StakingManager once the rebalance call returns. After every
///         exit path of `_stakeSurplus` — full stake, partial stake, or reverted stake —
///         the allowance from Core to the StakingManager must be zero.
contract OllaCoreStakeSurplusAllowanceTest is Test {
    /*//////////////////////////////////////////////////////////////
                                CONSTANTS
    //////////////////////////////////////////////////////////////*/

    uint256 internal constant DECIMALS = 1e18;

    /*//////////////////////////////////////////////////////////////
                                FIXTURES
    //////////////////////////////////////////////////////////////*/

    MockAztec internal asset;
    OllaCore internal core;
    OllaVault internal vault;
    StAztec internal stAztec;
    StakeAllowanceLeakStakingManager internal stakingManager;
    address internal governance;
    address internal alice;
    address internal operator;
    MockRewardsAccumulator internal rewardsAccumulator;
    MockSafetyModule internal safetyModule;

    /*//////////////////////////////////////////////////////////////
                                  SETUP
    //////////////////////////////////////////////////////////////*/

    function setUp() external {
        asset = new MockAztec(address(this));

        OllaCore coreImplementation = new OllaCore();
        ERC1967Proxy coreProxy = new ERC1967Proxy(address(coreImplementation), "");
        core = OllaCore(address(coreProxy));

        OllaVault vaultImplementation = new OllaVault();
        ERC1967Proxy vaultProxy = new ERC1967Proxy(address(vaultImplementation), "");
        vault = OllaVault(address(vaultProxy));

        governance = address(new MockOllaGovernance());
        stAztec = new StAztec(address(vault));
        stakingManager = new StakeAllowanceLeakStakingManager();
        operator = makeAddr("operator");

        rewardsAccumulator = new MockRewardsAccumulator(asset, address(core));
        safetyModule = new MockSafetyModule(address(core), address(vault));

        // Wire the staking manager mock with rewards/recipient so MockAccountingStakingManager
        // accounting hooks (harvestRewards, etc.) work — even though we're only exercising stake.
        stakingManager.setProviderRewardsRecipient(makeAddr("providerRewardsRecipient"));
        stakingManager.setRewardsToken(asset);
        stakingManager.setRewardsAccumulator(address(rewardsAccumulator));

        core.initialize(
            asset, stAztec, stakingManager, 500, 5_000, governance, rewardsAccumulator, address(safetyModule)
        );
        vault.initialize(asset, stAztec, address(core), governance);

        vm.prank(governance);
        core.setVault(address(vault));

        vm.prank(governance);
        core.unpause();
        vm.prank(governance);
        vault.unpause();

        alice = makeAddr("alice");

        // Advance past the 1-hour rebalance cooldown initialised in OllaCore.initialize().
        vm.warp(block.timestamp + 1 hours);
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _performDeposit(address owner, uint256 assets) internal returns (uint256 shares) {
        asset.mint(owner, assets);
        vm.prank(owner);
        asset.approve(address(vault), assets);
        vm.prank(owner);
        shares = vault.deposit(assets, owner, 0);
        return shares;
    }

    /// @notice Sets a deposit so rebalance routes the entire deposit through `_stakeSurplus`.
    function _setupSurplusToStake(uint256 depositAmount) internal {
        _performDeposit(alice, depositAmount);
        // Disable harvested rewards & unstaked funds so the rebalance reaches StakeSurplus
        // with a clean state.
        stakingManager.setHarvestedRewards(0);
        stakingManager.setUnstakedAmount(0);
    }

    /*//////////////////////////////////////////////////////////////
                          STAKE-SURPLUS ALLOWANCE HYGIENE
    //////////////////////////////////////////////////////////////*/

    /// @notice When `stakingManager.stake()` reverts, OllaCore must end the rebalance with
    ///         zero residual allowance from Core to the StakingManager. Refunding the
    ///         tokens is not enough — the approval set immediately before the call must
    ///         also be cleared.
    function test_StakeSurplus_RevertedStake_ClearsAllowance() external {
        uint256 depositAmount = 10 * DECIMALS;
        _setupSurplusToStake(depositAmount);

        // Force the staking manager to revert in stake(): exercises OllaCore's catch branch.
        stakingManager.setStakeShouldRevert(true);

        uint256 allowanceBefore = asset.allowance(address(core), address(stakingManager));
        assertEq(allowanceBefore, 0, "pre: no residual allowance from setup");

        vm.prank(operator);
        core.rebalance();

        uint256 allowanceAfter = asset.allowance(address(core), address(stakingManager));
        assertEq(allowanceAfter, 0, "approval from Core to StakingManager must be cleared after a reverted stake");
    }

    /// @notice A staking failure after withdrawals were finalized must leave the cycle
    ///         retryable rather than emit completion and consume the cooldown.
    function test_Rebalance_FinalizedWithdrawalAndRevertedStake_RetriesAndCompletes() external {
        uint256 depositAmount = 10 * DECIMALS;
        uint256 withdrawalShares = 4 * DECIMALS;
        _setupSurplusToStake(depositAmount);

        vm.prank(alice);
        uint256 requestId = vault.requestRedeem(withdrawalShares, alice, alice);

        stakingManager.setStakeShouldRevert(true);
        assertTrue(stakingManager.canStake(depositAmount - withdrawalShares), "pre: staking remains actionable");

        uint48 lastRebalanceBefore = core.lastRebalanceTimestamp();
        uint256 accountingTimestampBefore = core.latestReport().timestamp;
        vm.recordLogs();
        vm.prank(operator);
        (, uint256 finalizedAmount, uint256 stakedAmount,) = core.rebalance();

        assertEq(finalizedAmount, withdrawalShares, "withdrawal should finalize before staking fails");
        assertEq(stakedAmount, 0, "failed stake should report no progress");
        assertEq(vault.nextUnfinalizedWithdrawalRequestId(), requestId + 1, "withdrawal should remain finalized");
        assertEq(core.lastRebalanceTimestamp(), lastRebalanceBefore, "failed stake must not consume cooldown");
        assertEq(core.latestReport().timestamp, accountingTimestampBefore, "failed cycle must not publish accounting");

        IOllaCore.RebalanceProgress memory failedProgress = core.rebalanceProgress();
        assertEq(
            uint256(failedProgress.step),
            uint256(IOllaCore.RebalanceStep.StakeSurplus),
            "failed actionable stake should remain retryable"
        );
        assertEq(
            failedProgress.stakeRemaining,
            depositAmount - withdrawalShares,
            "failed stake should preserve the remaining amount"
        );

        bytes32 rebalancedTopic = keccak256("Rebalanced(uint256,uint256,uint256,uint256)");
        Vm.Log[] memory failureLogs = vm.getRecordedLogs();
        for (uint256 i = 0; i < failureLogs.length; ++i) {
            if (failureLogs[i].emitter == address(core) && failureLogs[i].topics.length != 0) {
                assertNotEq(failureLogs[i].topics[0], rebalancedTopic, "failed stake must not emit Rebalanced");
            }
        }

        // The in-progress cycle can be retried immediately, without waiting for cooldown.
        stakingManager.setStakeShouldRevert(false);
        vm.prank(operator);
        (, uint256 retriedFinalizedAmount, uint256 retriedStakedAmount,) = core.rebalance();

        assertEq(retriedFinalizedAmount, 0, "retry should not finalize the withdrawal twice");
        assertEq(retriedStakedAmount, depositAmount - withdrawalShares, "retry should stake the preserved surplus");

        IOllaCore.RebalanceProgress memory completedProgress = core.rebalanceProgress();
        assertEq(uint256(completedProgress.step), uint256(IOllaCore.RebalanceStep.Done), "retry should complete");
        assertEq(completedProgress.stakeRemaining, 0, "completed retry should clear remaining stake");
        assertGt(core.lastRebalanceTimestamp(), lastRebalanceBefore, "successful retry should advance cooldown");
        assertGt(core.latestReport().timestamp, accountingTimestampBefore, "successful retry should publish accounting");
    }

    /// @notice A caught out-of-gas stake call must preserve an actionable cycle just like
    ///         any other caught failure. Candidate gas limits are scanned linearly because
    ///         observed success around this failure mode is not monotonic.
    function test_Rebalance_CaughtStakeOutOfGas_RemainsRetryable() external {
        uint256 depositAmount = 10 * DECIMALS;
        uint256 withdrawalShares = 4 * DECIMALS;
        uint256 stakeAmount = depositAmount - withdrawalShares;
        _setupSurplusToStake(depositAmount);

        vm.prank(alice);
        uint256 requestId = vault.requestRedeem(withdrawalShares, alice, alice);

        stakingManager.setStakeShouldRunOutOfGas(true);
        assertTrue(stakingManager.canStake(stakeAmount), "pre: staking remains actionable");

        uint48 lastRebalanceBefore = core.lastRebalanceTimestamp();
        uint256 accountingTimestampBefore = core.latestReport().timestamp;
        uint256 snapshotId = vm.snapshotState();
        uint256 selectedGas;
        uint256 eip7825GasCap = 16_777_216;

        for (uint256 gasLimit = 8_000_000; gasLimit <= eip7825GasCap; gasLimit += 250_000) {
            vm.revertToState(snapshotId);
            vm.prank(operator);
            (bool success,) = address(core).call{ gas: gasLimit }(abi.encodeCall(core.rebalance, ()));
            if (!success) continue;

            IOllaCore.RebalanceProgress memory progress = core.rebalanceProgress();
            if (
                progress.step == IOllaCore.RebalanceStep.StakeSurplus && progress.stakeRemaining == stakeAmount
                    && vault.nextUnfinalizedWithdrawalRequestId() == requestId + 1
            ) {
                selectedGas = gasLimit;
                break;
            }
        }

        assertGt(selectedGas, 0, "should catch a stake subcall OOG and preserve progress");
        assertLe(selectedGas, eip7825GasCap, "selected gas must respect the EIP-7825 cap");

        vm.revertToState(snapshotId);
        vm.recordLogs();
        vm.prank(operator);
        (, uint256 finalizedAmount, uint256 failedStakedAmount,) = core.rebalance{ gas: selectedGas }();

        IOllaCore.RebalanceProgress memory failedProgress = core.rebalanceProgress();
        assertEq(uint256(failedProgress.step), uint256(IOllaCore.RebalanceStep.StakeSurplus));
        assertEq(failedProgress.stakeRemaining, stakeAmount);
        assertEq(finalizedAmount, withdrawalShares, "withdrawal should finalize before the stake OOG");
        assertEq(failedStakedAmount, 0);
        assertEq(vault.nextUnfinalizedWithdrawalRequestId(), requestId + 1, "withdrawal finalization must persist");
        assertEq(core.lastRebalanceTimestamp(), lastRebalanceBefore, "caught OOG must not consume cooldown");
        assertEq(core.latestReport().timestamp, accountingTimestampBefore, "caught OOG must not publish accounting");
        assertEq(asset.allowance(address(core), address(stakingManager)), 0, "caught OOG must clear allowance");
        assertEq(vault.bufferedAssets(), stakeAmount, "caught OOG must refund the remaining vault buffer");

        bytes32 rebalancedTopic = keccak256("Rebalanced(uint256,uint256,uint256,uint256)");
        Vm.Log[] memory failureLogs = vm.getRecordedLogs();
        for (uint256 i = 0; i < failureLogs.length; ++i) {
            if (failureLogs[i].emitter == address(core) && failureLogs[i].topics.length != 0) {
                assertNotEq(failureLogs[i].topics[0], rebalancedTopic, "caught OOG must not emit Rebalanced");
            }
        }

        stakingManager.setStakeShouldRunOutOfGas(false);
        vm.prank(operator);
        (, uint256 retriedFinalizedAmount, uint256 retriedStakedAmount,) = core.rebalance();

        assertEq(retriedFinalizedAmount, 0, "retry should not finalize the withdrawal twice");
        assertEq(retriedStakedAmount, stakeAmount, "retry should stake the preserved surplus");
        IOllaCore.RebalanceProgress memory completedProgress = core.rebalanceProgress();
        assertEq(uint256(completedProgress.step), uint256(IOllaCore.RebalanceStep.Done));
        assertEq(completedProgress.stakeRemaining, 0);
        assertEq(vault.nextUnfinalizedWithdrawalRequestId(), requestId + 1, "retry must not advance the queue twice");
        assertGt(core.lastRebalanceTimestamp(), lastRebalanceBefore, "successful retry should advance cooldown");
        assertGt(core.latestReport().timestamp, accountingTimestampBefore, "successful retry should publish accounting");
    }

    /// @notice When `stakingManager.stake()` accepts only a portion of the requested
    ///         amount, OllaCore must end the rebalance with zero residual allowance
    ///         from Core to the StakingManager. The unstaked excess is refunded to the
    ///         Vault, and the remaining approval (`stakeable - actualStaked`) must not
    ///         persist past the call.
    function test_StakeSurplus_PartialStake_ClearsAllowance() external {
        uint256 depositAmount = 10 * DECIMALS;
        uint256 partialAmount = 4 * DECIMALS; // StakingManager accepts only 4 of the 10 ether
        _setupSurplusToStake(depositAmount);

        // Configure partial-stake mode: stake() pulls `partialAmount` via transferFrom and
        // returns it. The remaining `depositAmount - partialAmount` is refunded to the Vault.
        stakingManager.setStakePartial(partialAmount);

        uint256 allowanceBefore = asset.allowance(address(core), address(stakingManager));
        assertEq(allowanceBefore, 0, "pre: no residual allowance from setup");

        vm.prank(operator);
        core.rebalance();

        uint256 allowanceAfter = asset.allowance(address(core), address(stakingManager));

        // Sanity: the partial-stake path executed — stakingManager pulled exactly `partialAmount`.
        assertEq(
            IERC20(address(asset)).balanceOf(address(stakingManager)),
            partialAmount,
            "stakingManager pulled the partial amount via transferFrom"
        );

        assertEq(allowanceAfter, 0, "approval from Core to StakingManager must be cleared after a partial stake");
    }
}
