// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.27;

import { Test } from "@forge-std/Test.sol";

import { ERC1967Proxy } from "@oz/proxy/ERC1967/ERC1967Proxy.sol";

import { OllaCore } from "src/core/OllaCore.sol";
import { IOllaCore } from "src/core/interfaces/IOllaCore.sol";
import { OllaVault } from "src/vault/OllaVault.sol";
import { StAztec } from "src/vault/StAztec.sol";
import { MockAztec } from "src/staking/mocks/MockAztec.sol";
import { MockRewardsAccumulator } from "src/core/mocks/MockRewardsAccumulator.sol";
import { MockSafetyModule } from "src/safetymodule/mocks/MockSafetyModule.sol";

import { MockOllaGovernance } from "test/mocks/MockOllaGovernance.sol";
import { StakeAllowanceLeakStakingManager } from "test/mocks/StakeAllowanceLeakStakingManager.sol";

/// @title OllaCoreUpgradeStakeSurplusTest
/// @notice Regression linkage: after a governance UUPS upgrade of OllaCore (empty upgrade
///         call, no initializer), the rebalance state machine must still preserve progress
///         through a caught zero-stake in the StakeSurplus step.
/// @dev Mirrors `test_Rebalance_FinalizedWithdrawalAndRevertedStake_RetriesAndCompletes` in
///      OllaCoreStakeSurplusAllowance.t.sol, but with an OllaCore upgrade performed between
///      setup and rebalance. This proves the upgrade does not break the StakeSurplus
///      zero-stake / retryable-progress behavior introduced in
///      "fix: preserve failed staking rebalance progress".
contract OllaCoreUpgradeStakeSurplusTest is Test {
    uint256 internal constant DECIMALS = 1e18;

    MockAztec internal asset;
    OllaCore internal core;
    OllaVault internal vault;
    StAztec internal stAztec;
    StakeAllowanceLeakStakingManager internal stakingManager;
    address internal governance;
    address internal operator;
    address internal alice;
    MockRewardsAccumulator internal rewardsAccumulator;
    MockSafetyModule internal safetyModule;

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
        alice = makeAddr("alice");

        rewardsAccumulator = new MockRewardsAccumulator(asset, address(core));
        safetyModule = new MockSafetyModule(address(core), address(vault));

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

        // Advance past the 1-hour rebalance cooldown initialised in OllaCore.initialize().
        vm.warp(block.timestamp + 1 hours);
    }

    /// @notice After upgrading OllaCore, a caught zero-stake in StakeSurplus must preserve
    ///         the retryable cycle (stakeRemaining intact, cooldown not consumed).
    function test_PostUpgrade_StakeSurplus_CaughtZeroStake_PreservesProgress() external {
        uint256 depositAmount = 10 * DECIMALS;
        uint256 withdrawalShares = 4 * DECIMALS;

        // Deposit + request a withdrawal so rebalance routes surplus through StakeSurplus.
        asset.mint(alice, depositAmount);
        vm.prank(alice);
        asset.approve(address(vault), depositAmount);
        vm.prank(alice);
        vault.deposit(depositAmount, alice, 0);

        vm.prank(alice);
        uint256 requestId = vault.requestRedeem(withdrawalShares, alice, alice);

        // Disable harvested rewards / unstaked funds for a clean StakeSurplus path.
        stakingManager.setHarvestedRewards(0);
        stakingManager.setUnstakedAmount(0);

        // Force stake() to revert: exercises OllaCore's caught-failure branch, which must
        // preserve the StakeSurplus cycle rather than emit completion and consume cooldown.
        stakingManager.setStakeShouldRevert(true);
        assertTrue(stakingManager.canStake(depositAmount - withdrawalShares), "pre: staking actionable");

        uint48 lastRebalanceBefore = core.lastRebalanceTimestamp();
        uint256 accountingTimestampBefore = core.latestReport().timestamp;

        // ---- Upgrade OllaCore (empty upgrade call, no initializer) ----
        OllaCore newImplementation = new OllaCore();
        vm.prank(governance);
        core.upgradeToAndCall(address(newImplementation), bytes(""));
        // storage-backed ledger survives the upgrade
        assertEq(core.protocolFeeBP(), 500, "protocolFeeBP preserved across upgrade");

        // Rebalance against the upgraded proxy: withdrawal finalizes, stake reverts (zero-stake),
        // but canStake(stakeRemaining) is true, so StakeSurplus is preserved and retryable.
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
            "failed actionable stake should remain retryable in StakeSurplus"
        );
        assertEq(
            failedProgress.stakeRemaining,
            depositAmount - withdrawalShares,
            "failed stake should preserve the remaining stake amount post-upgrade"
        );

        // Retry succeeds: stake the preserved surplus.
        stakingManager.setStakeShouldRevert(false);
        vm.prank(operator);
        (, uint256 retriedFinalizedAmount, uint256 retriedStakedAmount,) = core.rebalance();

        assertEq(retriedFinalizedAmount, 0, "retry should not finalize the withdrawal twice");
        assertEq(retriedStakedAmount, depositAmount - withdrawalShares, "retry should stake the preserved surplus");
        IOllaCore.RebalanceProgress memory completedProgress = core.rebalanceProgress();
        assertEq(uint256(completedProgress.step), uint256(IOllaCore.RebalanceStep.Done), "retry should complete");
        assertEq(completedProgress.stakeRemaining, 0, "completed retry should clear remaining stake");
        assertGt(core.lastRebalanceTimestamp(), lastRebalanceBefore, "successful retry should advance cooldown");
    }
}
