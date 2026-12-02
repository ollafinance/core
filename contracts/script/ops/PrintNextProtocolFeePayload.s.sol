// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.27;

import { console2 } from "@forge-std/console2.sol";
import { OllaCore } from "src/core/OllaCore.sol";
import { IOllaCore } from "src/core/interfaces/IOllaCore.sol";
import { OllaGovernance } from "src/governance/OllaGovernance.sol";
import { BaseScript } from "../base/BaseScript.s.sol";

/// @title PrintNextProtocolFeePayload
/// @notice Prints the next Safe payload for changing the Olla protocol fee through the governance timelock.
/// @dev The existing treasury split must match TREASURY_FEE_SPLIT_BP; this script never changes it implicitly.
contract PrintNextProtocolFeePayload is BaseScript {
    struct OperationState {
        bytes32 id;
        bool pending;
        bool ready;
        bool done;
        uint256 timestamp;
    }

    uint256 internal constant _BP_DIVISOR = 10_000;
    uint256 internal constant _TOTAL_STEPS = 2;

    function run() external view {
        string memory env = _deployEnv();
        address governance = _addrOrDeployment("GOVERNANCE_PROXY", "OllaGovernanceProxy", "GOVERNANCE_PROXY missing");
        address core = _addrOrDeployment("CORE", "OllaCoreProxy", "CORE missing");

        OllaGovernance gov = OllaGovernance(payable(governance));
        OllaCore ollaCore = OllaCore(core);

        require(gov.core() == core, "PrintNextProtocolFeePayload: governance/core mismatch");

        uint256 desiredFeeBP = vm.envUint("PROTOCOL_FEE_BP");
        uint256 expectedTreasurySplitBP = vm.envUint("TREASURY_FEE_SPLIT_BP");
        require(desiredFeeBP <= ollaCore.MAX_PROTOCOL_FEE_BP(), "PrintNextProtocolFeePayload: fee exceeds maximum");
        require(expectedTreasurySplitBP <= _BP_DIVISOR, "PrintNextProtocolFeePayload: invalid treasury split");

        uint256 currentFeeBP = ollaCore.protocolFeeBP();
        uint256 currentTreasurySplitBP = ollaCore.treasuryFeeSplitBP();
        require(
            currentTreasurySplitBP == expectedTreasurySplitBP,
            "PrintNextProtocolFeePayload: current treasury split differs from requested split"
        );

        bytes32 predecessor = bytes32(vm.envOr("PREDECESSOR", uint256(0)));
        bytes32 salt = bytes32(vm.envOr("SALT", uint256(0)));
        uint256 delay = gov.getMinDelay();
        bytes memory operationData = abi.encodeCall(OllaGovernance.setProtocolFeeBP, (desiredFeeBP));
        bytes32 operationId = gov.hashOperation(governance, 0, operationData, predecessor, salt);
        OperationState memory op = _operationState(gov, operationId);
        IOllaCore.RebalanceProgress memory progress = ollaCore.rebalanceProgress();
        bool executionReady = !ollaCore.paused() && progress.step == IOllaCore.RebalanceStep.Done;

        uint256 treasuryRewardShareBP = desiredFeeBP * currentTreasurySplitBP / _BP_DIVISOR;
        uint256 providerRewardShareBP = desiredFeeBP - treasuryRewardShareBP;
        uint256 depositorRewardShareBP = _BP_DIVISOR - desiredFeeBP;

        console2.log("env", env);
        console2.log("chainId", block.chainid);
        console2.log("governance", governance);
        console2.log("multisig (governanceAdmin)", gov.governanceAdmin());
        console2.log("timelock.minDelay", delay);
        console2.log("core", core);
        console2.log("protocolFeeBP.current", currentFeeBP);
        console2.log("protocolFeeBP.desired", desiredFeeBP);
        console2.log("treasuryFeeSplitBP.current", currentTreasurySplitBP);
        console2.log("treasuryFeeSplitBP.expected", expectedTreasurySplitBP);
        console2.log("rewardShareBP.depositors", depositorRewardShareBP);
        console2.log("rewardShareBP.treasury", treasuryRewardShareBP);
        console2.log("rewardShareBP.provider", providerRewardShareBP);
        console2.log("execution.corePaused", ollaCore.paused());
        console2.log("execution.rebalanceStep", uint256(progress.step));
        console2.log("execution.preconditionsMet", executionReady);

        if (currentFeeBP == desiredFeeBP) {
            console2.log("step", "Step 2/2: Protocol fee already configured");
            console2.log("step.index", uint256(2));
            console2.log("step.total", _TOTAL_STEPS);
            console2.log("next.action", "none");
            console2.log("next.status", "protocol_fee_already_configured");
            console2.log("next.step", "No protocol fee payload is required.");
            return;
        }

        _printNextAction(governance, operationData, predecessor, salt, delay, executionReady, op);
    }

    function _printNextAction(
        address governance,
        bytes memory operationData,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay,
        bool executionReady,
        OperationState memory op
    ) internal view {
        bool known = op.pending || op.ready || op.done;

        if (!known) {
            bytes memory payload = abi.encodeWithSignature(
                "schedule(address,uint256,bytes,bytes32,bytes32,uint256)",
                governance,
                0,
                operationData,
                predecessor,
                salt,
                delay
            );

            console2.log("step", "Step 1/2: Schedule OllaGovernance.setProtocolFeeBP(desired)");
            console2.log("step.index", uint256(1));
            console2.log("step.total", _TOTAL_STEPS);
            console2.log("next.action", "schedule_setProtocolFeeBP");
            _logPayloadContext(governance, predecessor, salt, op.id, payload);
            console2.log("next.step", "After this transaction is mined, rerun after the timelock delay.");
            return;
        }

        if (op.ready) {
            if (!executionReady) {
                console2.log("step", "Step 2/2: Execute protocol fee change (blocked by Core state)");
                console2.log("step.index", uint256(2));
                console2.log("step.total", _TOTAL_STEPS);
                console2.log("next.action", "blocked_core_not_executable");
                console2.log("upload.possible", false);
                console2.log("operation.id");
                console2.logBytes32(op.id);
                console2.log("next.step", "Core must be unpaused with rebalanceProgress.step == Done; then rerun.");
                return;
            }

            bytes memory payload = abi.encodeWithSignature(
                "execute(address,uint256,bytes,bytes32,bytes32)", governance, 0, operationData, predecessor, salt
            );

            console2.log("step", "Step 2/2: Execute OllaGovernance.setProtocolFeeBP(desired)");
            console2.log("step.index", uint256(2));
            console2.log("step.total", _TOTAL_STEPS);
            console2.log("next.action", "execute_setProtocolFeeBP");
            _logPayloadContext(governance, predecessor, salt, op.id, payload);
            console2.log("next.step", "After execution, rerun to confirm the protocol fee and split.");
            return;
        }

        if (op.done) {
            console2.log("step", "Step 2/2: Prior operation executed but live fee differs");
            console2.log("step.index", uint256(2));
            console2.log("step.total", _TOTAL_STEPS);
            console2.log("next.action", "blocked_reused_completed_operation");
            console2.log("operation.id");
            console2.logBytes32(op.id);
            console2.log("upload.possible", false);
            console2.log("next.step", "Choose a new nonzero SALT and rerun to create a distinct operation.");
            return;
        }

        console2.log("step", "Step 2/2: Execute protocol fee change (timelock wait)");
        console2.log("step.index", uint256(2));
        console2.log("step.total", _TOTAL_STEPS);
        console2.log("next.action", "wait_for_setProtocolFeeBP");
        console2.log("target.contractToCall", governance);
        console2.log("operation.id");
        console2.logBytes32(op.id);
        console2.log("upload.possible", false);
        console2.log("timelock.readyAt", op.timestamp);
        console2.log("timelock.secondsRemaining", op.timestamp > block.timestamp ? op.timestamp - block.timestamp : 0);
        console2.log("next.step", "Rerun at or after timelock.readyAt to generate the execute payload.");
    }

    function _logPayloadContext(
        address governance,
        bytes32 predecessor,
        bytes32 salt,
        bytes32 operationId,
        bytes memory payload
    ) internal pure {
        console2.log("target.contractToCall", governance);
        console2.log("target.value", uint256(0));
        console2.log("target.operationTarget", governance);
        console2.log("target.predecessor");
        console2.logBytes32(predecessor);
        console2.log("target.salt");
        console2.logBytes32(salt);
        console2.log("operation.id");
        console2.logBytes32(operationId);
        console2.log("payload");
        console2.logBytes(payload);
    }

    function _operationState(OllaGovernance gov, bytes32 operationId) internal view returns (OperationState memory op) {
        op.id = operationId;
        op.pending = gov.isOperationPending(operationId);
        op.ready = gov.isOperationReady(operationId);
        op.done = gov.isOperationDone(operationId);
        op.timestamp = gov.getTimestamp(operationId);
        return op;
    }
}
