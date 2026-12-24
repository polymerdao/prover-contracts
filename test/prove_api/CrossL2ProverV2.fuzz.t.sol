// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.0;

import {SigningBase} from "./utils/Signing.base.t.sol";
import {CrossL2ProverV2} from "../../contracts/core/prove_api/CrossL2ProverV2.sol";
import {SequencerSignatureVerifierV2} from "../../contracts/core/prove_api/SequencerSignatureVerifierV2.sol";

// Fuzzes the exported entrypoints of CrossL2ProverV2 that take untrusted input.
// - validators (validateEvent, validateSolLogs, verifyMembership): arbitrary input must never be
//   accepted, and tampering with a genuine proof must be detected.
// - pure extractors (parseEvent, inspectLogIdentifier, inspectPolymerState): structural/layout
//   consistency and no unexpected panics.
// ping() (no args) and const/immutable getters have nothing to fuzz and are excluded.
contract CrossL2ProverV2FuzzTest is SigningBase {
    CrossL2ProverV2 crossProverV2;
    bytes validProof;
    bytes validSolProof;

    function setUp() public {
        crossProverV2 = new CrossL2ProverV2(
            "proof_api",
            0x8D3921B96A3815F403Fb3a4c7fF525969d16f9E0,
            0x0000000000000000000000000000000000000000000000000000000000000385
        );
        validProof = load_proof("/test/prove_api/payload/op-proof-v2.hex");
        validSolProof = load_proof("/test/prove_api/payload/solana-proof.hex");
    }

    // ---------------------------------------------------------------- validateEvent

    function testFuzz_validateEvent_arbitraryNeverValidates(bytes calldata proof) public {
        vm.expectRevert();
        crossProverV2.validateEvent(proof);
    }

    // The topics/data split (numTopics, byte 125) is not committed, so it is malleable. A correct
    // consumer pins the topic count it expects. This mimics that consumer and is EXHAUSTIVE over every
    // byte (the mutation space is only validProof.length, so this beats random sampling): for each
    // single-byte flip that still validates and matches the topic count, the full event
    // (chainId, emitter, topics, data) must be byte-identical to the genuine one.
    function test_validateEvent_everyByteMutationIsTamperEvident() public view {
        (uint32 cId, address addr, bytes memory topics, bytes memory data) = crossProverV2.validateEvent(validProof);
        uint256 expectedTopicsLen = topics.length; // the count a consumer independently expects

        for (uint256 i = 0; i < validProof.length; i++) {
            bytes memory mutated = bytes.concat(validProof);
            mutated[i] = ~mutated[i]; // flip every bit of byte i

            try crossProverV2.validateEvent(mutated) returns (
                uint32 cId2, address addr2, bytes memory t2, bytes memory d2
            ) {
                if (t2.length != expectedTopicsLen) continue; // consumer rejects the unexpected topic count
                assertTrue(
                    cId2 == cId && addr2 == addr && keccak256(t2) == keccak256(topics)
                        && keccak256(d2) == keccak256(data),
                    "tampered byte passed the topic-count check with a different payload"
                );
            } catch {} // expected: tamper detected
        }
    }

    // Forgery resistance at the crypto boundary: the sequencer signs over (stateRoot, peptideHeight).
    // Starting from a genuine proof and tampering ONLY those signed fields keeps r/s/v well-formed, so
    // the call reaches the signature check and ECDSA recovers a different signer -- it must revert with
    // exactly InvalidSequencerSignature. Unlike arbitrary bytes (which die on early slicing), this
    // probes the actual signature check, and asserting the specific error proves *why* it was rejected.
    function testFuzz_validateEvent_tamperedSignedFieldRejected(uint256 bytePos, uint8 mask) public {
        bytes memory m = bytes.concat(validProof);
        m[_signedFieldByte(bytePos)] ^= bytes1(uint8(bound(mask, 1, type(uint8).max))); // guarantee a flip

        vm.expectRevert(SequencerSignatureVerifierV2.InvalidSequencerSignature.selector);
        crossProverV2.validateEvent(m);
    }

    // ---------------------------------------------------------------- validateSolLogs

    function testFuzz_validateSolLogs_arbitraryNeverValidates(bytes calldata proof) public {
        vm.expectRevert();
        crossProverV2.validateSolLogs(proof);
    }

    // Same signed fields gate validateSolLogs; tampering them is rejected at the signature check too.
    function testFuzz_validateSolLogs_tamperedSignedFieldRejected(uint256 bytePos, uint8 mask) public {
        bytes memory m = bytes.concat(validSolProof);
        m[_signedFieldByte(bytePos)] ^= bytes1(uint8(bound(mask, 1, type(uint8).max)));

        vm.expectRevert(SequencerSignatureVerifierV2.InvalidSequencerSignature.selector);
        crossProverV2.validateSolLogs(m);
    }

    // Exhaustive single-byte, constant-length tamper-evidence: every flip either reverts or returns
    // the identical (chainId, programID, logs). Note the scope: the proof commits the messages joined
    // together (keccak256(programID || concat(logMessages))), but NOT the message count or the
    // per-message boundaries, so this single-byte check does not cover a coordinated re-encoding that
    // keeps the joined bytes the same while changing the split. That malleability is exercised by
    // test_validateSolLogs_splitIsMalleable below, and consumers must join the messages rather than
    // read them entry by entry (see Polymer's Solana proving guide, "Verifying the Message on EVM").
    function test_validateSolLogs_everyByteMutationIsTamperEvident() public view {
        (uint32 cId, bytes32 prog, string[] memory logs) = crossProverV2.validateSolLogs(validSolProof);
        bytes32 logsHash = keccak256(abi.encode(logs));

        for (uint256 i = 0; i < validSolProof.length; i++) {
            bytes memory mutated = bytes.concat(validSolProof);
            mutated[i] = ~mutated[i]; // flip every bit of byte i

            try crossProverV2.validateSolLogs(mutated) returns (uint32 cId2, bytes32 prog2, string[] memory logs2) {
                assertTrue(
                    cId2 == cId && prog2 == prog && keccak256(abi.encode(logs2)) == logsHash,
                    "tampered byte produced different accepted solana logs"
                );
            } catch {} // expected: tamper detected
        }
    }

    // The message count (byte 117) and the per-message length prefixes are not part of the signed
    // value or the proof key, only the joined message bytes are. So a genuine proof can be re-encoded
    // with a different split that still validates. A correct consumer joins logMessages and checks the
    // joined text; it must not read entries one by one or trust logMessages.length. This test takes a
    // genuine one-message proof ("Initialized") and re-splits the same bytes into two accepted
    // messages ("Init", "ialized"), confirming the joined text is unchanged.
    function test_validateSolLogs_splitIsMalleable() public view {
        bytes memory genuine = load_proof("/test/prove_api/payload/solana-proof-2.hex");
        (uint32 cId, bytes32 prog, string[] memory logs) = crossProverV2.validateSolLogs(genuine);
        assertEq(logs.length, 1);
        assertEq(logs[0], "Initialized");

        string[] memory resplit = new string[](2);
        resplit[0] = "Init";
        resplit[1] = "ialized";
        (uint32 cId2, bytes32 prog2, string[] memory logs2) = crossProverV2.validateSolLogs(_reSplit(genuine, resplit));

        assertEq(cId2, cId);
        assertEq(prog2, prog);
        assertEq(logs2.length, 2); // a different split of the SAME signed proof is accepted
        assertEq(logs2[0], "Init");
        assertEq(logs2[1], "ialized");
        assertEq(_join(logs2), _join(logs)); // the committed value, the joined text, is unchanged
    }

    // Rebuilds a Solana proof with the same header, programID, txSignature and iavl proof, but a
    // caller-chosen message split. Only the count byte and the length prefixes change, so the signed
    // value keccak256(programID || concat(messages)) and the membership proof are untouched.
    function _reSplit(bytes memory genuine, string[] memory messages) internal pure returns (bytes memory out) {
        uint256 n = uint8(genuine[117]);
        uint256 end = 214;
        for (uint256 i = 0; i < n; i++) {
            end = (uint256(uint8(genuine[end])) << 8) | uint8(genuine[end + 1]);
        }
        bytes memory head = new bytes(214);
        for (uint256 i = 0; i < 214; i++) {
            head[i] = genuine[i];
        }
        head[117] = bytes1(uint8(messages.length));

        bytes memory section;
        uint256 cursor = 214;
        for (uint256 i = 0; i < messages.length; i++) {
            cursor = cursor + 2 + bytes(messages[i]).length;
            section = abi.encodePacked(section, bytes2(uint16(cursor)), bytes(messages[i]));
        }
        bytes memory iavl = new bytes(genuine.length - end);
        for (uint256 i = 0; i < iavl.length; i++) {
            iavl[i] = genuine[end + i];
        }
        return abi.encodePacked(head, section, iavl);
    }

    function _join(string[] memory parts) internal pure returns (bytes memory joined) {
        for (uint256 i = 0; i < parts.length; i++) {
            joined = abi.encodePacked(joined, parts[i]);
        }
    }

    // ---------------------------------------------------------------- verifyMembership

    // Membership cannot be forged from arbitrary input: with an attacker-chosen root that is
    // independent of the sha256-derived prehash, this must revert (matching a 256-bit hash by
    // chance is infeasible). Real safety comes from validateEvent passing the *signed* root here.
    function testFuzz_verifyMembership_arbitraryNeverProves(
        bytes32 root,
        bytes calldata key,
        bytes32 value,
        bytes calldata proof
    ) public {
        vm.expectRevert(); // InvalidProofRoot or out-of-bounds
        crossProverV2.verifyMembership(root, key, value, proof);
    }

    // ---------------------------------------------------------------- parseEvent

    // Scoped to 0-4 topics: the valid domain for an Ethereum log (1 signature + up to 3 indexed).
    // NOTE: parseEvent overflows for numTopics >= 8 (it computes `32 * numTopics` in uint8); that is
    // a separate contract bug, out of the honest input range exercised here.
    function testFuzz_parseEvent_structuralConsistency(bytes calldata rawEvent, uint8 numTopics) public {
        numTopics = uint8(bound(numTopics, 0, 4));
        uint256 topicsEnd = uint256(numTopics) * 32 + 20;

        if (rawEvent.length < topicsEnd) {
            vm.expectRevert();
            crossProverV2.parseEvent(rawEvent, numTopics);
            return;
        }

        (address emitter, bytes memory topics, bytes memory data) = crossProverV2.parseEvent(rawEvent, numTopics);
        assertEq(emitter, address(bytes20(rawEvent[:20])));
        assertEq(topics.length, uint256(numTopics) * 32);
        assertEq(data.length, rawEvent.length - topicsEnd);
    }

    // ---------------------------------------------------------------- inspectors (pure)
    // These are unsigned offset extractors, so fuzzing raw bytes only re-tests slicing. Instead we
    // mutate a genuine (full-length) proof and assert the inspector agrees with what validateEvent
    // actually validated — a real cross-function consistency property, with no panic on valid input.

    // Any mutation that still validates must report the same source chain validateEvent committed to.
    function testFuzz_inspectLogIdentifier_matchesValidatedChain(uint256 pos, uint8 mask) public view {
        bytes memory m = bytes.concat(validProof);
        pos = bound(pos, 0, m.length - 1);
        if (mask != 0) m[pos] = bytes1(uint8(m[pos]) ^ mask);

        (uint32 srcChain,,,) = crossProverV2.inspectLogIdentifier(m);
        try crossProverV2.validateEvent(m) returns (uint32 cId, address, bytes memory, bytes memory) {
            assertEq(cId, srcChain, "inspector chainId disagrees with validated chainId");
        } catch {}
    }

    // The signature commits to (stateRoot, height); any mutation that still validates cannot have
    // altered the state root or height the inspector reports.
    function testFuzz_inspectPolymerState_matchesValidatedState(uint256 pos, uint8 mask) public view {
        (bytes32 root0, uint64 height0,) = crossProverV2.inspectPolymerState(validProof);

        bytes memory m = bytes.concat(validProof);
        pos = bound(pos, 0, m.length - 1);
        if (mask != 0) m[pos] = bytes1(uint8(m[pos]) ^ mask);

        try crossProverV2.validateEvent(m) returns (uint32, address, bytes memory, bytes memory) {
            (bytes32 root1, uint64 height1,) = crossProverV2.inspectPolymerState(m);
            assertTrue(root1 == root0 && height1 == height0, "validated state root/height drifted");
        } catch {}
    }

    // Maps a fuzzed index onto a byte the sequencer actually signs: stateRoot [0:32] then
    // peptideHeight [101:109] (layout per CrossL2ProverV2.validateEvent). r/s/v are left untouched.
    function _signedFieldByte(uint256 bytePos) internal pure returns (uint256) {
        uint256 i = bound(bytePos, 0, 39); // 32 state-root bytes + 8 peptide-height bytes
        return i < 32 ? i : 101 + (i - 32);
    }
}
