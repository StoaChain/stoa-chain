# signed_list vector generator

Regenerates the `signed_list` signature fixtures after a change to the hash
preimage. Written for the H9 domain-separation change (see
[`../08-pact4-removal-order.md`](../08-pact4-removal-order.md) section 8.4).

**This is not part of the build.** It is a one-off tool kept here because the
alternative was losing it: the upstream fixtures carried no private key, so they
could only be discarded rather than recomputed, and that constraint shaped two
separate design decisions before it was removed. A proper generator belongs with
the verifier corpus; treat this as the stopgap it is.

Compile against the built library, from the project root:

    cabal exec -- ghc -O0 docs/pact6/vector-gen/VectorGen.hs \
      -o /tmp/vectorgen -outputdir /tmp/vgout

`PackageImports` is required and already in the source: `Data.ByteArray`,
`Data.ByteString.Base16` and the `Pact.Core.*` modules are each exposed by two
packages in this project's environment, and the `.ghc.environment` file cabal
writes re-exposes them, so `-hide-package` does not help.

**That applies to a standalone `ghc` run like the one above, and only to it.**
Inside a cabal target the declared dependency list disambiguates — `ram` is the
declared byte-array package, not `memory` — so a plain `import Data.ByteArray`
resolves uniquely and needs no pragma. Do not copy `PackageImports` into a test
module to fix an ambiguity there; the fix there is to stop adding `memory` to
`build-depends`, which is what creates the ambiguity in the first place. Both
mistakes have been made once each: the pragma is needed here, and was not needed
in the verifier corpus.

## What it does

1. Reimplements the **old, untagged** fold and checks it reproduces the committed
   upstream constant `faf3fd67..825d`. This is the part that matters: digests
   taken from `hashListPreimage` pin the implementation but cannot validate it,
   so without this check a regeneration would be consistent with its own mistake.
   If this check fails, do not trust anything else it prints.
2. Emits the new inner-list digest, the compressed test public key, and the
   signature.
3. Asserts the selective-disclosure equivalence still holds -- a nested list and
   its precomputed digest must produce the same top-level digest, or the shared
   `tagDigest` is wrong.
4. Checks the three collision shapes H9 closes are in fact distinct.

The signing key is fixed and published in the source header. It signs nothing but
test fixtures.
