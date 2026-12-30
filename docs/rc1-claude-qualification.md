# Oracle Claude compatibility with Astrid RC2

Legacy `rc1` filenames and evidence field names are retained; the fixed producer pin below is RC2.

The dedicated workflow tests the fixed Astrid `v2027.1.0-rc.2` GNU x86_64
archive with the real Oracle candidate and published stable AOS. It does not
change either product's production runtime pin or signed release inventory.
The native Ubuntu job, matching the existing signed rehearsal, installs distro Bubblewrap, its supported AppArmor
user-namespace profile, and FUSE prerequisites. Descriptor-bind support is
required, and the normal AOS installer still runs its real host sandbox probes.
No global user-namespace restriction is disabled and no setuid helper is added.

Before provisioning, the workflow uses its own `GITHUB_TOKEN` to read the
cross-repository Astrid Actions artifact. It requires the fixed repository,
release tag push, signed annotated tag object, source commit, successful GNU
build, artifact ID, producer run, and artifact ZIP/archive SHA256. Those values
are fixed in `scripts/oracle_rc1_runtime.py`; no dispatch input selects code,
providers, URLs, commands, or a different runtime. Missing access or artifacts
fail closed and preserve the incomplete producer receipt. No credential is
created automatically.

Oracle assets use the existing build, keyless sign/verify, and exact inventory
scripts. The verification identity is this canonical compatibility workflow's
actual main or review-branch identity. This is caller-authenticated rehearsal
material passed through the existing local-assets interface, not an expansion
of the public installer's accepted release-signing identities.

The RC2 compatibility job also downloads the current published Oracle release,
verifies all six primary assets against that exact tag's canonical release
workflow Sigstore identity and signed timestamps, checks the exact inventory
and BLAKE3 manifest, and requires every primary payload to equal the deterministic
rebuild byte-for-byte before installation. Rehearsal signatures may differ;
product payloads may not. A changed or unavailable published payload fails this
job rather than allowing an assumed source equivalence. Evidence records the
published signing identity and asset SHA256 values.

The ordinary qualification script first clears any runtime override, installs
published stable AOS, and provisions the real prior Oracle 2026.10.2. Only after
a confirmed stop does the optional RC mode set AOS's supported absolute
`UNICITY_AOS_RUNTIME_BIN` package-manager override to the authenticated complete
RC bundle. It then runs candidate upgrade, restart, repair, and strict Claude
hook-owned startup in that same retained home. It never rewrites AOS release
metadata. Distro Apply's bundled-runtime guard remains enforced: an upgrade
that needs an incompatible dependency reconciliation fails rather than
skipping the operation or substituting a provider.

Each running checkpoint requires AOS status to name the RC version and PID,
`/proc/PID/exe` to resolve to the exact staged RC daemon, current-user ownership,
and the live executable SHA256 to match the authenticated archive. The selected
CLI's reported version and compiled commit must also match. Explicit restart
and hook-owned restart require a replacement PID. All coinstalled tools and
the archive are rehashed at each checkpoint. The existing receipt, strict hook
reply, stopped teardown, and workspace cleanup gates remain active.

Evidence includes the accepted AOS channel, prior/candidate receipts, producer
identity, per-phase runtime bindings and status, logs, and the final result.
PASS is emitted only after successful teardown. If the strict adapter fails,
failure-only diagnostics may repeat the same real AOS hook command with the
adapter's existing private session credential and collect bounded stderr from
the verified owned daemon. Known credential and synthetic prompt values are
redacted. This diagnostic never replaces the failed adapter result or turns
that journey into a pass; it makes no provider or executable substitution. Native runtime calls receive
no GitHub or Actions/OIDC credentials from the qualification step.

This checks the real adapter and runtime, not a physical reboot or host GUI.
It makes no MCP, signed AOS composition, Codewall installer, public publication,
notarization, provider-bypass, or full runtime proof claim. Successful standalone
RC Linux qualification does not substitute for this installed Oracle journey.
