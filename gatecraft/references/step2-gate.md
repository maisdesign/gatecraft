# Step 2 — Objective test/review gate (write this *before* dispatching, not after)

# Step 2.5 — Code review, distinct from the gate

**You were routed here because SKILL.md is about to define a Step 2 gate or apply Step 2.5 review.** Read this file in full before writing the gate into a dispatch prompt (Step 1 stage 4) and again before the Step 1 stage 10 merge-review decision — the gate and the review are separate, commonly confused controls, and getting either wrong (a fake gate, a skipped review tier, an overridden blocking verdict) is exactly the class of shortcut this file exists to prevent.

## Step 2 — Objective test/review gate

For every dispatched bead, write a concrete, mechanical definition of done in its prompt. Prefer, in order:

1. **Existing automated test/lint/build**, with exact command, only if it covers the changed risk. Inspect coverage rather than relying on a green suite that never exercises the changed behavior; pair insufficient coverage with tier 2 or 3.
2. **A targeted ad-hoc script/one-liner written before dispatch.** Examples include a zero-match grep, a required/forbidden selector check, or a language lint. Put the exact check in the prompt as the acceptance criterion and rerun it yourself afterward.
3. **A real runtime check for behavioral work.** Make the sequence repeatable even when manually executed, and include cleanup such as deleting a test record.

Run the chosen gate before dispatch and record its actual unsigned decimal exit and failing checks as `phase=baseline result=observed`; the baseline is an observation, not a passing gate or pass receipt. Surface a red baseline before work instead of discovering it later and waving it through as "unrelated." Afterward report the delta as pre-existing, fixed, and newly broken: "fails exactly as before" and "passes" are different outcomes. **A red baseline never authorizes itself:** when the unsigned baseline token contains any digit 1–9, including leading-zero forms, require the canonical `baseline-expected-gap` identifier in both declared `required` and observed `evidence`. The marker must correspond to a specifically named expected or pre-existing implementation gap plus direct user authority already persisted before dispatch; the marker alone is not permission and arbitrary or unmarked red remains fail-closed. In attended mode, continue only after the explicit GC-1.4 decision is recorded. In unattended mode, continue only when the already-persisted standing policy or terminal scope explicitly authorizes that named gap and the receipt carries the marker; otherwise stop. Every continuing chain still requires green integration/premerge and postmerge receipts, preserves the unchanged marker-bearing requirement set, and observes the marker through those phases.

The gate must be repeatable with a declared timeout/budget. Slow e2e/build gates are valid; a fast subset may guide iteration, but the full gate decides merge. If no mechanical gate exists for pure visual/aesthetic judgment, say so and inspect directly; never invent a fake gate. If the gate's runtime is not even installed (e.g. no Node/`npm` on PATH), either install it with permission or downgrade honestly to static code inspection and say so in the ledger — a gate you could not actually execute is never a `result=pass`.

Declare complete evidence identifiers before baseline and keep them unchanged through integration/premerge and postmerge; an observation that checks color but omits required dimensions is incomplete and blocks. Bind each phase to the canonical aggregate fingerprint and apply the exact recipe in `receipt-protocol.md`.

## Step 2.5 — Code review, distinct from the gate

The gate tests behavior; review separately evaluates security, design, and maintainability. Choose by risk:

- For narrow, low-risk, reversible work, the orchestrator's deliberate inspection during verification is enough.
- For security-sensitive, architectural, or wide-blast-radius work—including auth, payments, personal data, shared infrastructure, and reusable patterns—dispatch an adversarial reviewer, ideally a different tool/profile, before merge. Prompt it to find problems, not to confirm that the change looks fine.
- Every Step 0.10 path always gets that dedicated tier.

The implementer must never be the only reviewer. For a nontrivial orchestrator-authored edit, obtain another profile's adversarial look. A deliberate second pass by the same orchestrator is an acceptable substitute **only when no second profile is available and the work is not security-sensitive, architectural, wide-blast-radius, or a 0.10 path** — those tiers always require a different reviewer identity, never a second self-pass.

A clean dedicated review returns to the normal merge path. If review finds a real problem, route the fix through Step 1 rather than applying an ad-hoc patch: use the original implementer for small mechanical fixes or another for structural misses, define its own Step 2 gate, and repeat the required review tier before merge. A prior review never waives re-review after its requested change. **Never override a reviewer's blocking ("not safe to merge") verdict with your own countervailing judgment** — a review exists precisely to be a check the orchestrator isn't the sole judge of; clear it only by genuinely fixing the finding and getting re-review, or by explicit user sign-off after showing them the finding (lived, established twice as precedent in one project). If the auto-mode classifier itself blocks a merge as self-approval even though the review came from a different profile, do not try to force it through — escalate to multiple independent reviewers and/or get the user's explicit authorization on the full synthesis.

Record `REVIEW_PASS`, `REVIEW_BLOCK`, `REVIEW_INCONCLUSIVE`, or `REVIEW_CLARIFY` against the exact integration artifact SHA. Treat malformed or unresolved blocks and every inconclusive outcome as blocking. Permit at most one clarification, keep it with the original reviewer and source/review identity, and fail closed on a second clarification or reviewer swap. Apply the exact sequence and reference rules in `receipt-protocol.md`.
