#!/usr/bin/env node

import { execSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

const args = process.argv.slice(2);
const argMap = new Map();
for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (!arg.startsWith("--")) {
        continue;
    }
    const key = arg.slice(2);
    const value = args[i + 1];
    if (value && !value.startsWith("--")) {
        argMap.set(key, value);
        i += 1;
    } else {
        argMap.set(key, "true");
    }
}

const contractName = argMap.get("contract");
const fixturePath = argMap.get("fixture");
const outputPath = argMap.get("output");
const strict = argMap.get("strict") === "true" || argMap.has("strict");

const contractsRoot = path.resolve(__dirname, "..");

type StorageLayout = {
    storage?: Array<Record<string, unknown>>;
    types?: Record<string, unknown>;
};

/**
 * Compiler-generated AST/type numeric IDs (e.g. `t_struct(Foo)1234_storage`) change on every
 * recompile when unrelated AST offsets shift, even when the storage layout is semantically
 * identical. These functions strip the compiler-internal numeric suffix from type keys and
 * from `type` strings so that only real semantic differences (slot, offset, label, type,
 * structure/member, encoding, base relationships, byte width) are flagged.
 *
 * @param value A type key (e.g. `t_struct(CoreModules)10693_storage`) or a type string
 *   appearing in storage entries / member types (e.g. `t_struct(CoreModules)10693_storage`).
 * @returns The value with any trailing `)N` and `)N_storage` numeric compiler ID removed,
 *   or the value unchanged when it contains no numeric compiler ID.
 */
function stripCompilerId(value: unknown): string {
    if (typeof value !== "string") {
        return JSON.stringify(value);
    }
    // Strip a trailing `)N` or `)N_storage` compiler id suffix while preserving `_storage`:
    //   t_struct(CoreModules)10693_storage -> t_struct(CoreModules)_storage
    //   t_contract(IERC20)1019 -> t_contract(IERC20)
    //   t_uint256 -> t_uint256  (unchanged)
    const stripped = value.replace(/\)\d+(_storage)?$/, (_match, storageSuffix) => `)${storageSuffix || ""}`);
    return stripped;
}

function stableStringify(value: unknown): string {
    if (value === null || typeof value !== "object") {
        return JSON.stringify(value);
    }
    if (Array.isArray(value)) {
        return `[${value.map(stableStringify).join(",")}]`;
    }
    const objectValue = value as Record<string, unknown>;
    const keys = Object.keys(objectValue).sort();
    const entries: string[] = keys.map((key) => `${JSON.stringify(key)}:${stableStringify(objectValue[key])}`);
    return `{${entries.join(",")}}`;
}

function runForgeInspect(contract: string): StorageLayout {
    const output = execSync(`forge inspect ${contract} storage-layout --json`, {
        cwd: contractsRoot,
        encoding: "utf8",
        stdio: ["ignore", "pipe", "pipe"],
    });

    return JSON.parse(output);
}

/** Returns a canonical, ID-normalized type key for matching fixture types to current types. */
function canonicalTypeKey(typeKey: string): string {
    return stripCompilerId(typeKey);
}

/**
 * Normalizes a single storage-layout `type` entry for comparison. All compiler-generated numeric
 * IDs are stripped from the key and from any nested `type`/`base` strings so that only semantic
 * structure is compared. Returns a normalized copy of the entry.
 */
function normalizeTypeEntry(entry: Record<string, unknown>): Record<string, unknown> {
    const normalized: Record<string, unknown> = {};
    for (const [key, value] of Object.entries(entry)) {
        if (key === "type" || key === "base") {
            normalized[key] = stripCompilerId(value);
        } else if (key === "members") {
            normalized[key] = normalizeMemberList(Array.isArray(value) ? value : []);
        } else {
            normalized[key] = value;
        }
    }
    return normalized;
}

function normalizeMemberList(members: Array<unknown>): Array<Record<string, unknown>> {
    return members.map((member) => {
        const entry = member as Record<string, unknown>;
        const normalized: Record<string, unknown> = {};
        for (const [key, value] of Object.entries(entry)) {
            if (key === "type") {
                normalized[key] = stripCompilerId(value);
            } else {
                normalized[key] = value;
            }
        }
        return normalized;
    });
}

/**
 * Compares two storage-layout `types` maps keyed by canonical (ID-stripped) type keys.
 * Semantic fields (`label`, `encoding`, `numberOfBytes`, `base`, `members`) are compared;
 * compiler-generated AST/type numeric IDs are normalized away.
 */
function diffTypeEntries(
    currentTypes: Record<string, any>,
    fixtureTypes: Record<string, any>,
    differences: string[]
) {
    // Index both sides by canonical (ID-normalized) type key.
    const currentByCanonical = new Map<string, Record<string, any>>();
    const currentKeys = Object.keys(currentTypes);
    for (const rawKey of currentKeys) {
        currentByCanonical.set(canonicalTypeKey(rawKey), normalizeTypeEntry(currentTypes[rawKey]));
    }

    const fixtureByCanonical = new Map<string, Record<string, any>>();
    const fixtureRawKeys = Object.keys(fixtureTypes);
    for (const rawKey of fixtureRawKeys) {
        fixtureByCanonical.set(canonicalTypeKey(rawKey), normalizeTypeEntry(fixtureTypes[rawKey]));
    }

    const currentCanonKeys = new Set(currentByCanonical.keys());
    const fixtureCanonKeys = new Set(fixtureByCanonical.keys());

    for (const key of fixtureCanonKeys) {
        if (!currentCanonKeys.has(key)) {
            differences.push(`types key missing in current layout: ${key}`);
        }
    }
    for (const key of currentCanonKeys) {
        if (!fixtureCanonKeys.has(key)) {
            differences.push(`types key missing in fixture: ${key}`);
        }
    }

    const keysToCompare = Array.from(currentCanonKeys).filter((key) => fixtureCanonKeys.has(key));
    for (const key of keysToCompare) {
        const currentType = currentByCanonical.get(key)!;
        const fixtureType = fixtureByCanonical.get(key)!;
        const fields = ["label", "encoding", "numberOfBytes", "base"];
        for (const field of fields) {
            if (currentType[field] !== fixtureType[field]) {
                differences.push(
                    `types[${key}].${field} mismatch: expected ${fixtureType[field]}, got ${currentType[field]}`
                );
            }
        }

        const currentMembers = Array.isArray(currentType.members) ? currentType.members : [];
        const fixtureMembers = Array.isArray(fixtureType.members) ? fixtureType.members : [];
        if (currentMembers.length !== fixtureMembers.length) {
            differences.push(
                `types[${key}].members length mismatch: expected ${fixtureMembers.length}, got ${currentMembers.length}`
            );
        }

        const memberLength = Math.min(currentMembers.length, fixtureMembers.length);
        for (let i = 0; i < memberLength; i += 1) {
            const currentMember = currentMembers[i];
            const fixtureMember = fixtureMembers[i];
            const memberFields = ["label", "slot", "offset", "type"];
            for (const field of memberFields) {
                if (currentMember[field] !== fixtureMember[field]) {
                    differences.push(
                        `types[${key}].members[${i}].${field} mismatch: expected ${fixtureMember[field]}, got ${currentMember[field]}`
                    );
                }
            }
        }

        if (strict && stableStringify(currentType) !== stableStringify(fixtureType)) {
            differences.push(`types[${key}] full entry mismatch`);
        }
    }
}

function diffStorageEntries(
    currentStorage: Array<Record<string, unknown>>,
    fixtureStorage: Array<Record<string, unknown>>,
    differences: string[]
) {
    if (currentStorage.length !== fixtureStorage.length) {
        differences.push(
            `storage length mismatch: expected ${fixtureStorage.length}, got ${currentStorage.length}`
        );
    }

    const compareLength = Math.min(currentStorage.length, fixtureStorage.length);
    for (let i = 0; i < compareLength; i += 1) {
        const currentEntry = currentStorage[i];
        const fixtureEntry = fixtureStorage[i];
        const fields = ["label", "slot", "offset", "type", "contract"];
        for (const field of fields) {
            const currentValue = currentEntry[field];
            const fixtureValue = fixtureEntry[field];
            const currentNormalized = field === "type" ? stripCompilerId(currentValue) : currentValue;
            const fixtureNormalized = field === "type" ? stripCompilerId(fixtureValue) : fixtureValue;
            if (currentNormalized !== fixtureNormalized) {
                differences.push(
                    `storage[${i}].${field} mismatch: expected ${fixtureNormalized}, got ${currentNormalized}`
                );
            }
        }
        if (strict && stableStringify(currentEntry) !== stableStringify(fixtureEntry)) {
            differences.push(`storage[${i}] full entry mismatch`);
        }
    }
}

function main() {
    if (!contractName || !fixturePath) {
        console.error(
            "Usage: node contracts/upgrade/check-storage-layout.ts --contract <Contract> --fixture <fixture.json> [--output <path>] [--strict]"
        );
        process.exit(1);
    }
    const fixtureAbsolute = path.resolve(process.cwd(), fixturePath);
    const outputAbsolute = outputPath ? path.resolve(process.cwd(), outputPath) : null;
    const currentLayout = runForgeInspect(contractName);
    const fixtureLayout: StorageLayout = JSON.parse(fs.readFileSync(fixtureAbsolute, "utf8"));

    if (outputAbsolute) {
        fs.mkdirSync(path.dirname(outputAbsolute), { recursive: true });
        fs.writeFileSync(outputAbsolute, `${JSON.stringify(currentLayout, null, 2)}\n`);
    }

    const differences: string[] = [];
    const currentStorage = Array.isArray(currentLayout.storage) ? currentLayout.storage : [];
    const fixtureStorage = Array.isArray(fixtureLayout.storage) ? fixtureLayout.storage : [];
    const currentTypes = currentLayout.types && typeof currentLayout.types === "object" ? currentLayout.types : {};
    const fixtureTypes = fixtureLayout.types && typeof fixtureLayout.types === "object" ? fixtureLayout.types : {};

    diffStorageEntries(currentStorage, fixtureStorage, differences);
    diffTypeEntries(currentTypes as Record<string, any>, fixtureTypes as Record<string, any>, differences);

    if (differences.length > 0) {
        console.error("Storage layout mismatch detected:");
        for (const difference of differences.slice(0, 20)) {
            console.error(`- ${difference}`);
        }
        if (differences.length > 20) {
            console.error(`- ...and ${differences.length - 20} more differences`);
        }
        process.exit(1);
    }

    console.log(`Storage layout matches fixture for ${contractName}.`);
}

// Only run the CLI when invoked directly as the entry file, so importing this module for tests
// does not execute main. Comparing resolved paths against import.meta.url avoids matching
// check-storage-layout.test.ts and works regardless of how tsx sets process.argv[1].
const _selfPath = fileURLToPath(import.meta.url);
const _isEntryFile = Boolean(process.argv[1]) && path.resolve(process.argv[1]) === _selfPath;
if (_isEntryFile) {
    main();
}

export {
    stripCompilerId,
    canonicalTypeKey,
    normalizeTypeEntry,
    normalizeMemberList,
    diffStorageEntries,
    diffTypeEntries,
    runForgeInspect,
    stableStringify,
};
