// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.27;

import { console2 } from "@forge-std/console2.sol";
import { IOllaGovernance } from "src/governance/IOllaGovernance.sol";
import { BaseScript } from "../base/BaseScript.s.sol";

/// @title GenerateOllaCoreUpgradeArtifact
/// @notice Generates a machine-readable JSON artifact with the exact OllaCore governance
///         timelock calldata (schedule + execute) for an OllaCore UUPS upgrade.
/// @dev View-only: never broadcasts, never writes on-chain state. Writes a JSON artifact to
///      `contracts/upgrade/artifacts/olla-core-upgrade-<env>.json` when
///      `OLLA_WRITE_ARTIFACT=true` is set.
///
/// All calldata is deterministic from the inputs below, so the artifact can be produced
/// offline and reviewed before any transaction is submitted to Safe/governance.
///
/// Required env:
///   GOVERNANCE_ADDRESS  Address of OllaGovernance (live mainnet, or local simulation).
///   CORE_PROXY          Address of the OllaCore ERC-1967 proxy.
///   CORE_IMPLEMENTATION Candidate OllaCore implementation (newly built, deployed separately).
///   TIMELOCK_DELAY      Governance timelock min delay in seconds (read from live state).
///
/// Optional env:
///   PREDECESSOR         bytes32 predecessor (default 0).
///   SALT                bytes32 salt (default 0).
///   CANDIDATE_LABEL     Label for the candidate implementation (default "local").
///   OLLA_WRITE_ARTIFACT Set to "true" to write the JSON artifact file.
contract GenerateOllaCoreUpgradeArtifact is BaseScript {
    bytes32 internal constant _IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    function run() external {
        string memory env = _deployEnv();

        address governance = vm.envAddress("GOVERNANCE_ADDRESS");
        address coreProxy = vm.envAddress("CORE_PROXY");
        address candidate = vm.envAddress("CORE_IMPLEMENTATION");
        uint256 delay = vm.envUint("TIMELOCK_DELAY");
        bytes32 predecessor = bytes32(vm.envOr("PREDECESSOR", uint256(0)));
        bytes32 salt = bytes32(vm.envOr("SALT", uint256(0)));
        string memory candidateLabel = vm.envExists("CANDIDATE_LABEL") ? vm.envString("CANDIDATE_LABEL") : "local";
        bool writeArtifact = vm.envOr("OLLA_WRITE_ARTIFACT", false);

        require(governance != address(0), "GenerateOllaCoreUpgradeArtifact: GOVERNANCE_ADDRESS required");
        require(coreProxy != address(0), "GenerateOllaCoreUpgradeArtifact: CORE_PROXY required");
        require(candidate != address(0), "GenerateOllaCoreUpgradeArtifact: CORE_IMPLEMENTATION required");
        require(delay > 0, "GenerateOllaCoreUpgradeArtifact: TIMELOCK_DELAY required and nonzero");

        // Empty upgrade call: no initializer / migration data.
        bytes memory upgradeData = abi.encodeCall(IOllaGovernance.upgradeCore, (candidate, bytes("")));
        bytes32 operationId = keccak256(abi.encode(governance, uint256(0), upgradeData, predecessor, salt));

        bytes memory schedulePayload = abi.encodeWithSignature(
            "schedule(address,uint256,bytes,bytes32,bytes32,uint256)",
            governance,
            uint256(0),
            upgradeData,
            predecessor,
            salt,
            delay
        );
        bytes memory executePayload = abi.encodeWithSignature(
            "execute(address,uint256,bytes,bytes32,bytes32)", governance, uint256(0), upgradeData, predecessor, salt
        );

        console2.log("env", env);
        console2.log("governance", governance);
        console2.log("core.proxy", coreProxy);
        console2.log("candidate.implementation", candidate);
        console2.log("candidate.label", candidateLabel);
        console2.log("timelock.minDelay", delay);
        console2.log("operation.id", _bytes32ToHex(operationId));
        console2.log("upgradeCall.data", string.concat("0x", _bytesToHex(upgradeData)));
        console2.log("schedule.payload", string.concat("0x", _bytesToHex(schedulePayload)));
        console2.log("execute.payload", string.concat("0x", _bytesToHex(executePayload)));

        if (writeArtifact) {
            _writeArtifact(
                env,
                governance,
                coreProxy,
                candidate,
                candidateLabel,
                delay,
                predecessor,
                salt,
                operationId,
                upgradeData,
                schedulePayload,
                executePayload
            );
        }
    }

    function _writeArtifact(
        string memory env,
        address governance,
        address coreProxy,
        address candidate,
        string memory candidateLabel,
        uint256 delay,
        bytes32 predecessor,
        bytes32 salt,
        bytes32 operationId,
        bytes memory upgradeData,
        bytes memory schedulePayload,
        bytes memory executePayload
    ) internal {
        string memory dir = string.concat(vm.projectRoot(), "/upgrade/artifacts");
        vm.createDir(dir, true);
        string memory path = string.concat(dir, "/olla-core-upgrade-", env, ".json");
        string memory labelsKey = "ollaCoreUpgradeLabels";
        vm.serializeString(labelsKey, "governance", env);
        vm.serializeString(labelsKey, "core.proxy", env);
        string memory labels = vm.serializeString(labelsKey, "candidate.implementation", candidateLabel);

        string memory json = string.concat(
            "{\n",
            "  \"network\": ",
            _jsonString(env),
            ",\n",
            "  \"generatedAt\": ",
            _uint256ToString(block.timestamp),
            ",\n",
            "  \"generatedBy\": \"GenerateOllaCoreUpgradeArtifact\",\n",
            "  \"description\": \"OllaCore UUPS governance upgrade calldata (schedule + execute). Empty upgrade call (no initializer/migration).\",\n",
            "  \"labels\": ",
            labels,
            ",\n",
            "  \"addresses\": {\n",
            "    \"governance\": \"",
            _addressToString(governance),
            "\",\n",
            "    \"core.proxy\": \"",
            _addressToString(coreProxy),
            "\",\n",
            "    \"candidate.implementation\": \"",
            _addressToString(candidate),
            "\"\n",
            "  },\n",
            "  \"governance\": {\n",
            "    \"minDelay\": ",
            _uint256ToString(delay),
            ",\n",
            "    \"predecessor\": \"",
            _bytes32ToHex(predecessor),
            "\",\n",
            "    \"salt\": \"",
            _bytes32ToHex(salt),
            "\",\n",
            "    \"operationId\": \"",
            _bytes32ToHex(operationId),
            "\"\n",
            "  },\n",
            "  \"upgradeCall\": {\n",
            "    \"target\": \"OllaGovernance (governance timelock self-call)\",\n",
            "    \"data\": \"0x",
            _bytesToHex(upgradeData),
            "\",\n",
            "    \"note\": \"Empty upgrade call, no initializer or migration\"\n",
            "  },\n",
            "  \"schedule\": {\n",
            "    \"target\": \"",
            _addressToString(governance),
            "\",\n",
            "    \"value\": 0,\n",
            "    \"signature\": \"schedule(address,uint256,bytes,bytes32,bytes32,uint256)\",\n",
            "    \"data\": \"0x",
            _bytesToHex(schedulePayload),
            "\",\n",
            "    \"decoded\": {\n",
            "      \"target\": \"",
            _addressToString(governance),
            "\",\n",
            "      \"value\": 0,\n",
            "      \"data\": \"0x",
            _bytesToHex(upgradeData),
            "\",\n",
            "      \"predecessor\": \"",
            _bytes32ToHex(predecessor),
            "\",\n",
            "      \"salt\": \"",
            _bytes32ToHex(salt),
            "\",\n",
            "      \"delay\": ",
            _uint256ToString(delay),
            "\n",
            "    }\n",
            "  },\n",
            "  \"execute\": {\n",
            "    \"target\": \"",
            _addressToString(governance),
            "\",\n",
            "    \"value\": 0,\n",
            "    \"signature\": \"execute(address,uint256,bytes,bytes32,bytes32)\",\n",
            "    \"data\": \"0x",
            _bytesToHex(executePayload),
            "\",\n",
            "    \"decoded\": {\n",
            "      \"target\": \"",
            _addressToString(governance),
            "\",\n",
            "      \"value\": 0,\n",
            "      \"data\": \"0x",
            _bytesToHex(upgradeData),
            "\",\n",
            "      \"predecessor\": \"",
            _bytes32ToHex(predecessor),
            "\",\n",
            "      \"salt\": \"",
            _bytes32ToHex(salt),
            "\"\n",
            "    }\n",
            "  }\n",
            "}\n"
        );
        vm.writeFile(path, json);
        console2.log("artifact.written", path);
    }

    function _bytes32ToHex(bytes32 b) internal pure returns (string memory) {
        return string.concat("0x", _bytesToHex(abi.encodePacked(b)));
    }

    function _bytesToHex(bytes memory b) internal pure returns (string memory) {
        if (b.length == 0) return "";
        bytes memory alphabet = "0123456789abcdef";
        bytes memory encoded = new bytes(b.length * 2);
        for (uint256 i; i < b.length; i++) {
            encoded[i * 2] = alphabet[uint256(uint8(b[i] >> 4))];
            encoded[i * 2 + 1] = alphabet[uint256(uint8(b[i] & 0x0f))];
        }
        return string(encoded);
    }
}
