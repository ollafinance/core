import assert from "node:assert";
import {
    diffStorageEntries,
    diffTypeEntries,
    stripCompilerId,
    canonicalTypeKey,
} from "./check-storage-layout.ts";

type Layout = {
    storage: Array<Record<string, unknown>>;
    types: Record<string, unknown>;
};

/** Builds a minimal OllaCore-like storage entry. */
function storageEntry(
    slot: string | number,
    offset: number,
    label: string,
    type: string,
    contract = "src/core/OllaCore.sol:OllaCore"
): Record<string, unknown> {
    return { astId: 9999, contract, label, offset, slot: String(slot), type };
}

/** Builds a minimal type entry. */
function typeEntry(
    key: string,
    label: string,
    encoding = "inplace",
    numberOfBytes = "32",
    base: string | null = null,
    members: Array<Record<string, unknown>> | undefined = undefined
): Record<string, unknown> {
    const entry: Record<string, unknown> = { label, encoding, numberOfBytes };
    if (base !== null) entry.base = base;
    if (members !== undefined) entry.members = members;
    return entry;
}

function member(label: string, slot: string | number, offset: number, type: string): Record<string, unknown> {
    return { label, offset, slot: String(slot), type };
}

function runTypes(currentTypes: Record<string, unknown>, fixtureTypes: Record<string, unknown>): string[] {
    const differences: string[] = [];
    diffTypeEntries(currentTypes as Record<string, any>, fixtureTypes as Record<string, any>, differences);
    return differences;
}

function runStorage(
    currentStorage: Array<Record<string, unknown>>,
    fixtureStorage: Array<Record<string, unknown>>
): string[] {
    const differences: string[] = [];
    diffStorageEntries(currentStorage, fixtureStorage, differences);
    return differences;
}

// ---------------------------------------------------------------------------
// stripCompilerId / canonicalTypeKey normalization
// ---------------------------------------------------------------------------

{
    assert.strictEqual(stripCompilerId("t_struct(CoreModules)10693_storage"), "t_struct(CoreModules)_storage");
    assert.strictEqual(stripCompilerId("t_contract(IERC20)1019"), "t_contract(IERC20)");
    assert.strictEqual(stripCompilerId("t_uint256"), "t_uint256");
    assert.strictEqual(stripCompilerId("t_uint16"), "t_uint16");
    assert.strictEqual(canonicalTypeKey("t_struct(CoreModules)10693_storage"), "t_struct(CoreModules)_storage");
    assert.strictEqual(canonicalTypeKey("t_struct(CoreModules)10673_storage"), "t_struct(CoreModules)_storage");
    console.log("ok: stripCompilerId / canonicalTypeKey normalization");
}

// ---------------------------------------------------------------------------
// 1. Equivalent shifted IDs PASS (numeric ID churn only, semantic identical)
// ---------------------------------------------------------------------------

{
    const fixture: Layout = {
        storage: [
            storageEntry(0, 0, "_modules", "t_struct(CoreModules)10673_storage"),
            storageEntry(6, 0, "_cumulativeRewards", "t_uint256"),
            storageEntry(23, 0, "protocolFeeBP", "t_uint16"),
            storageEntry(23, 2, "treasuryFeeSplitBP", "t_uint16"),
        ],
        types: {
            "t_struct(CoreModules)10673_storage": typeEntry(
                "t_struct(CoreModules)10673_storage",
                "struct IOllaCore.CoreModules",
                "inplace",
                "192"
            ),
            "t_uint256": typeEntry("t_uint256", "uint256", "inplace", "32"),
            "t_uint16": typeEntry("t_uint16", "uint16", "inplace", "2"),
        },
    };

    // Same semantics, but every compiler numeric ID shifted and astId changed.
    const current: Layout = {
        storage: [
            { ...storageEntry(0, 0, "_modules", "t_struct(CoreModules)10693_storage"), astId: 7063 },
            { ...storageEntry(6, 0, "_cumulativeRewards", "t_uint256"), astId: 7066 },
            { ...storageEntry(23, 0, "protocolFeeBP", "t_uint16"), astId: 7081 },
            { ...storageEntry(23, 2, "treasuryFeeSplitBP", "t_uint16"), astId: 7084 },
        ],
        types: {
            "t_struct(CoreModules)10693_storage": typeEntry(
                "t_struct(CoreModules)10693_storage",
                "struct IOllaCore.CoreModules",
                "inplace",
                "192"
            ),
            "t_uint256": typeEntry("t_uint256", "uint256", "inplace", "32"),
            "t_uint16": typeEntry("t_uint16", "uint16", "inplace", "2"),
        },
    };

    assert.deepStrictEqual(runStorage(current.storage, fixture.storage), []);
    assert.deepStrictEqual(runTypes(current.types, fixture.types), []);
    console.log("ok: equivalent shifted IDs pass");
}

// ---------------------------------------------------------------------------
// 2. Semantic changes FAIL
// ---------------------------------------------------------------------------

// 2a. slot change
{
    const fixture: Layout = {
        storage: [storageEntry(0, 0, "_modules", "t_struct(CoreModules)10673_storage")],
        types: { "t_struct(CoreModules)10673_storage": typeEntry("t_struct(CoreModules)10673_storage", "struct X", "inplace", "192") },
    };
    const current: Layout = {
        storage: [storageEntry(1, 0, "_modules", "t_struct(CoreModules)10693_storage")],
        types: { "t_struct(CoreModules)10693_storage": typeEntry("t_struct(CoreModules)10693_storage", "struct X", "inplace", "192") },
    };
    const diffs = runStorage(current.storage, fixture.storage);
    assert(diffs.length > 0, "expected slot change to be detected");
    assert(diffs.some((d) => d.includes("storage[0].slot")), "expected slot mismatch: " + JSON.stringify(diffs));
    console.log("ok: slot change fails");
}

// 2b. offset change
{
    const fixture: Layout = {
        storage: [storageEntry(23, 0, "protocolFeeBP", "t_uint16")],
        types: { "t_uint16": typeEntry("t_uint16", "uint16", "inplace", "2") },
    };
    const current: Layout = {
        storage: [storageEntry(23, 4, "protocolFeeBP", "t_uint16")],
        types: { "t_uint16": typeEntry("t_uint16", "uint16", "inplace", "2") },
    };
    const diffs = runStorage(current.storage, fixture.storage);
    assert(diffs.length > 0, "expected offset change to be detected");
    assert(diffs.some((d) => d.includes("storage[0].offset")), "expected offset mismatch: " + JSON.stringify(diffs));
    console.log("ok: offset change fails");
}

// 2c. label change
{
    const fixture: Layout = {
        storage: [storageEntry(23, 0, "protocolFeeBP", "t_uint16")],
        types: { "t_uint16": typeEntry("t_uint16", "uint16", "inplace", "2") },
    };
    const current: Layout = {
        storage: [storageEntry(23, 0, "renamedFeeBP", "t_uint16")],
        types: { "t_uint16": typeEntry("t_uint16", "uint16", "inplace", "2") },
    };
    const diffs = runStorage(current.storage, fixture.storage);
    assert(diffs.length > 0, "expected label change to be detected");
    assert(diffs.some((d) => d.includes("storage[0].label")), "expected label mismatch: " + JSON.stringify(diffs));
    console.log("ok: label change fails");
}

// 2d. type change (storage entry type field)
{
    const fixture: Layout = {
        storage: [storageEntry(23, 0, "protocolFeeBP", "t_uint16")],
        types: { "t_uint16": typeEntry("t_uint16", "uint16", "inplace", "2") },
    };
    const current: Layout = {
        storage: [storageEntry(23, 0, "protocolFeeBP", "t_uint32")],
        types: {
            "t_uint16": typeEntry("t_uint16", "uint16", "inplace", "2"),
            "t_uint32": typeEntry("t_uint32", "uint32", "inplace", "4"),
        },
    };
    const diffs = runStorage(current.storage, fixture.storage);
    assert(diffs.length > 0, "expected type change to be detected");
    assert(diffs.some((d) => d.includes("storage[0].type")), "expected type mismatch: " + JSON.stringify(diffs));
    console.log("ok: type change fails");
}

// 2e. types encoding change
{
    const fixture: Layout = {
        storage: [],
        types: { "t_bytes": typeEntry("t_bytes", "bytes", "inline", "32") },
    };
    const current: Layout = {
        storage: [],
        types: { "t_bytes": typeEntry("t_bytes", "bytes", "inplace", "32") },
    };
    const diffs = runTypes(current.types, fixture.types);
    assert(diffs.length > 0, "expected encoding change to be detected");
    assert(diffs.some((d) => d.includes("encoding")), "expected encoding mismatch: " + JSON.stringify(diffs));
    console.log("ok: encoding change fails");
}

// 2f. types numberOfBytes change
{
    const fixture: Layout = {
        storage: [],
        types: { "t_uint16": typeEntry("t_uint16", "uint16", "inplace", "2") },
    };
    const current: Layout = {
        storage: [],
        types: { "t_uint16": typeEntry("t_uint16", "uint16", "inplace", "4") },
    };
    const diffs = runTypes(current.types, fixture.types);
    assert(diffs.length > 0, "expected numberOfBytes change to be detected");
    assert(diffs.some((d) => d.includes("numberOfBytes")), "expected numberOfBytes mismatch: " + JSON.stringify(diffs));
    console.log("ok: numberOfBytes change fails");
}

// 2g. types base relationship change
{
    const fixture: Layout = {
        storage: [],
        types: { "t_array(t_uint256)49_storage": typeEntry("t_array(t_uint256)49_storage", "uint256[49]", "inplace", "1568", "t_uint256") },
    };
    const current: Layout = {
        storage: [],
        types: { "t_array(t_uint256)49_storage": typeEntry("t_array(t_uint256)49_storage", "uint256[49]", "inplace", "1568", "t_uint16") },
    };
    const diffs = runTypes(current.types, fixture.types);
    assert(diffs.length > 0, "expected base change to be detected");
    assert(diffs.some((d) => d.includes(".base")), "expected base mismatch: " + JSON.stringify(diffs));
    console.log("ok: base relationship change fails");
}

// 2h. members structural change (slot/offset/label/type of a member)
{
    const fixture: Layout = {
        storage: [],
        types: {
            "t_struct(Foo)1_storage": typeEntry(
                "t_struct(Foo)1_storage",
                "struct Foo",
                "inplace",
                "64",
                null,
                [member("a", 0, 0, "t_uint256"), member("b", 0, 32, "t_uint256")]
            ),
        },
    };
    const current: Layout = {
        storage: [],
        types: {
            "t_struct(Foo)2_storage": typeEntry(
                "t_struct(Foo)2_storage",
                "struct Foo",
                "inplace",
                "64",
                null,
                [member("a", 0, 0, "t_uint256"), member("b", 0, 16, "t_uint16")]
            ),
        },
    };
    const diffs = runTypes(current.types, fixture.types);
    assert(diffs.length > 0, "expected member structural change to be detected");
    const joined = diffs.join("|");
    assert(joined.includes("members[1]"), "expected members[1] mismatch: " + joined);
    console.log("ok: member structural change fails");
}

// 2i. types key added / removed (real structural change, not ID churn)
{
    const fixture: Layout = {
        storage: [],
        types: {
            "t_uint16": typeEntry("t_uint16", "uint16", "inplace", "2"),
            "t_uint256": typeEntry("t_uint256", "uint256", "inplace", "32"),
        },
    };
    const current: Layout = {
        storage: [],
        types: {
            "t_uint16": typeEntry("t_uint16", "uint16", "inplace", "2"),
            // t_uint256 removed, t_uint32 added (different semantics, not just ID)
            "t_uint32": typeEntry("t_uint32", "uint32", "inplace", "4"),
        },
    };
    const diffs = runTypes(current.types, fixture.types);
    assert(diffs.length > 0, "expected types key change to be detected");
    const joined = diffs.join("|");
    assert(joined.includes("missing"), "expected missing key detection: " + joined);
    console.log("ok: types key added/removed fails");
}

console.log("\nAll check-storage-layout tests passed.");
