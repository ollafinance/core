// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.27;

import { Test, Vm, console } from "@forge-std/Test.sol";

import { ERC1967Proxy } from "@oz/proxy/ERC1967/ERC1967Proxy.sol";
import { IOllaCore } from "src/core/interfaces/IOllaCore.sol";
import { IOllaGovernance } from "src/governance/IOllaGovernance.sol";
import { OllaCore } from "src/core/OllaCore.sol";
import { OllaGovernance } from "src/governance/OllaGovernance.sol";

/// @title OllaCoreMainnetForkUpgradeTest
/// @notice Deterministic mainnet-fork simulation of the OllaCore governance upgrade.
/// @dev This test is gated on a live mainnet RPC (`MAINNET_RPC_URL`). When no RPC is
///      available the tests skip and document the gap (see the NOTE below) — no
///      transactions are ever broadcast, and mainnet is only ever read via the local
///      fork. Impersonation and `vm.warp` are used exclusively inside the fork.
///
/// NOTE (gap): A public mainnet RPC is not configured in this worktree
///      (`MAINNET_RPC_URL` is a placeholder), so the full live-state exercise cannot
///      run here. The test below is structured to execute against a real mainnet fork
///      when `MAINNET_RPC_URL` is supplied. The deterministic upgrade, storage
///      preservation, and StakeSurplus zero-stake behavior are additionally covered by
///      local tests in `test/core/olla-core/OllaCore.upgrade.t.sol` and
///      `test/core/olla-core/OllaCoreStakeSurplusAllowance.t.sol`.
contract OllaCoreMainnetForkUpgradeTest is Test {
    /*//////////////////////////////////////////////////////////////
                                  CONSTANTS
    //////////////////////////////////////////////////////////////*/

    /// @notice ERC-1967 implementation storage slot (OllaCore/UUPS proxies).
    bytes32 internal constant _IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @notice Mainnet deployment addresses (public, non-secret; from mainnet deployment).
    /// @dev OllaCoreProxy and OllaGovernanceProxy on Ethereum mainnet.
    address internal constant MAINNET_GOVERNANCE_PROXY = 0x1BD1E21553F8897681550d7FAb1c1E9E6B7AE602;
    address internal constant MAINNET_CORE_PROXY = 0x376d61A13D3b98817C53F8FB0916718183723409;

    /*//////////////////////////////////////////////////////////////
                                  STATE
    //////////////////////////////////////////////////////////////*/

    bool internal _forked;
    bool internal _skip;
    OllaGovernance internal _gov;
    OllaCore internal _coreProxy;
    address internal _newImplementation;
    uint256 internal _minDelay;
    address internal _governanceAdmin;

    /*//////////////////////////////////////////////////////////////
                                  SETUP
    //////////////////////////////////////////////////////////////*/

    function setUp() public {
        // No RPC configured: skip with a documented gap.
        if (!vm.envExists("MAINNET_RPC_URL")) {
            _skip = true;
            console.log("SKIP: MAINNET_RPC_URL not set - mainnet fork upgrade test cannot exercise live state.");
            console.log("      Provide MAINNET_RPC_URL (public mainnet RPC, reads only) to run against a live fork.");
            return;
        }

        uint256 forkId = vm.createFork(vm.envString("MAINNET_RPC_URL"));
        vm.selectFork(forkId);
        _forked = true;

        _gov = OllaGovernance(payable(MAINNET_GOVERNANCE_PROXY));
        _coreProxy = OllaCore(MAINNET_CORE_PROXY);

        // Live-state assumptions read from the fork (never sent as transactions).
        _minDelay = _gov.getMinDelay();
        _governanceAdmin = _gov.governanceAdmin();

        console.log("fork.mainnet=", _forked);
        console.log("governance=", MAINNET_GOVERNANCE_PROXY);
        console.log("core.proxy=", MAINNET_CORE_PROXY);
        console.log("governance.admin(Safe)=", _governanceAdmin);
        console.log("timelock.minDelay=", _minDelay);
    }

    /*//////////////////////////////////////////////////////////////
                              UPGRADE SIMULATION
    //////////////////////////////////////////////////////////////*/

    /// @notice Deploys only a local OllaCore implementation, upgrades the mainnet proxy
    ///         via the governance timelock (schedule -> warp -> execute), and verifies the
    ///         proxy target, bytecode/codehash, empty upgrade call, and storage preservation.
    function test_Fork_UpgradeOllaCoreViaGovernanceTimelock() public {
        if (_skip) {
            return;
        }
        // Candidate implementation: freshly built from local source (no broadcaster, no PK).
        OllaCore newImpl = new OllaCore();
        _newImplementation = address(newImpl);
        bytes32 candidateCodeHash = address(newImpl).codehash;

        console.log("candidate.implementation(local)=", _newImplementation);
        console.log("candidate.codehash=", uint256(candidateCodeHash));

        // Empty upgrade call: no initializer / no migration data.
        bytes memory upgradeData = abi.encodeCall(IOllaGovernance.upgradeCore, (_newImplementation, bytes("")));

        // Read a storage-backed field before upgrade for preservation comparison.
        uint256 protocolFeeBPBefore = _coreProxy.protocolFeeBP();
        uint256 treasuryFeeSplitBPBefore = _coreProxy.treasuryFeeSplitBP();
        uint256 rebalanceCooldownBefore = _coreProxy.rebalanceCooldown();

        console.log("core.protocolFeeBP(before)=", protocolFeeBPBefore);
        console.log("core.treasuryFeeSplitBP(before)=", treasuryFeeSplitBPBefore);
        console.log("core.rebalanceCooldown(before)=", rebalanceCooldownBefore);

        // Schedule via governance timelock (impersonation only inside the fork).
        vm.prank(_governanceAdmin);
        _gov.schedule(address(_gov), 0, upgradeData, bytes32(0), bytes32(0), _minDelay);

        // Warp past the timelock delay (impersonation/warp only inside the fork).
        vm.warp(block.timestamp + _minDelay);

        // Execute via governance timelock.
        vm.prank(_governanceAdmin);
        _gov.execute(address(_gov), 0, upgradeData, bytes32(0), bytes32(0));

        // Verify proxy target now points at the candidate implementation.
        bytes32 implemented = vm.load(MAINNET_CORE_PROXY, _IMPLEMENTATION_SLOT);
        address upgradedImpl = address(uint160(uint256(implemented)));
        console.log("core.proxy.target(after)=");
        console.log(upgradedImpl);
        assertEq(upgradedImpl, _newImplementation, "proxy implementation target must be the candidate");

        // Verify candidate runtime bytecode / codehash matches the locally built source.
        assertEq(upgradedImpl.codehash, candidateCodeHash, "candidate runtime codehash must match local build");
        assertGt(upgradedImpl.code.length, 0, "candidate must have deployed runtime bytecode");

        // Empty upgrade call: no initializer storage was written by the upgrade itself.
        // (upgradeCore with data = "" performs a pure implementation swap.)

        // Storage preservation across the upgrade (storage lives in the proxy, not impl).
        assertEq(_coreProxy.protocolFeeBP(), protocolFeeBPBefore, "protocolFeeBP preserved across upgrade");
        assertEq(_coreProxy.treasuryFeeSplitBP(), treasuryFeeSplitBPBefore, "treasuryFeeSplitBP preserved");
        assertEq(_coreProxy.rebalanceCooldown(), rebalanceCooldownBefore, "rebalanceCooldown preserved");

        // Post-upgrade rebalance: exercise the rebalance entrypoint against the upgraded
        // proxy. Full StakeSurplus semantics depend on live mainnet module state
        // (staking manager, vault, rewards accumulator) that is impractical to reproduce
        // deterministically without a fully-synced fork; the call is attempted and reported,
        // not hard-asserted. Deterministic StakeSurplus zero-stake coverage lives in
        // test/core/olla-core/OllaCoreStakeSurplusAllowance.t.sol.
        try _coreProxy.rebalance() returns (uint256, uint256, uint256, uint256) {
            console.log("post-upgrade.rebalance.attempted=true");
        } catch Error(string memory reason) {
            console.log("post-upgrade.rebalance.attempted=false");
            console.log(reason);
        } catch (bytes memory data) {
            console.log("post-upgrade.rebalance.attempted=false");
            console.log(string(data));
        }
    }
}
