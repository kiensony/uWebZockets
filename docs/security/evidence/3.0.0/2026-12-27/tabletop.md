# Private disclosure tabletop

Codex ran this offline walk-through on 2026-12-29 UTC against the
[disclosure procedure](../../../disclosure.md), the
[public policy](../../../../../SECURITY.md) and the
[release checklist](../../../../../CI_CD_PIPELINE.md#release-checklist).
It exercises [SB-05](../../../../security_boundaries.md#sb-05).
There was one facilitator and no live reporter or maintainer. Times below
are **simulated UTC**. The training project, feature, identifiers and
versions are fictional. This record describes no µWebZockets incident.
No mail, requests for identifiers, advisory drafts or releases were sent.

## Exercise log

| Simulated time | Input | Decision and observable outcome |
| --- | --- | --- |
| Day 1 09:00 | An anonymous report says the fictional Training Exporter adds a private exercise label to shared output. It includes a synthetic label and no customer data. | Located both private addresses in the public policy. Drafted the acknowledgement below, assigned DRILL-01, recorded anonymity and a backup contact role. Kept the report out of the public tracker. |
| Day 1 10:00 | Assume a restricted fixture confirms that only the optional export mode carries the label. | Map to the kind of data boundary covered by SB-63. Prioritize as high for the exercise because the output crosses tenants. Record the opt-in precondition. No numeric score without a reviewed vector. |
| Day 1 11:00 | The reporter proposes Day 3 12:00 publication. A second report cites the same issue. | Merge the case references privately. Agree on daily 12:00 updates, one request owner, an authority check and an embargo checkpoint on Day 2. Leave the ID pending. The coordinator cannot infer advisory permissions from Git access. |
| Day 2 09:00 | Development regression changes from failing to passing in the scenario. The latest released minor still fails. An older snapshot is also affected. | Require a separate backport and verification record for the supported minor. Give the older user upgrade guidance. The latest changelog headings are unreleased, and this checkout has no release tags. Check the published line independently before a real advisory. |
| Day 2 12:00 | A release check is still pending and one proposed notification has no confirmed contact. | Withhold a fixed-version announcement. Draft a mitigation and revised checkpoint. Ask the reporter and backup coordinator privately to confirm the change. An unanswered message cannot approve it. |
| Day 3 10:00 | Assume the backport passes review. The reporter still requests anonymity. | Compare both supported lines, regression evidence, release readiness, identifier status and public text. Remove all attribution. Require a named release maintainer to authorize publication. Stop before any external action. |
| Day 3 12:00 | Rehearse an approved release and a delivery failure on paper. | Pair the advisory with release notes and changelog. Check source availability and hashes before saying fixed. Retry a failed notification through a confirmed channel. Schedule the next update and later CVE cross-link. |

## Draft acknowledgement

> DRILL-01 received privately. We are checking the optional exporter on the
> development and released lines. Please confirm the affected settings and
> keep the report private during coordination. We have recorded your request
> for anonymity. Our next exercise update is Day 2 at 12:00 UTC.

## Draft advisory

**DRILL-01, Training Exporter, Day 3 12:00 UTC.** Identifier pending. The
fictional 1.1.0 release and development snapshots before training revision B
can include a private label in shared output when optional export is enabled.
The exercise rates impact high because another tenant can see the label.
Deployments with export disabled are unaffected. Disable export until the
exercise-only 1.1.1 source or revision B is available. Verify its published
hash and confirm the private label is absent from the exercise fixture.
Check the same advisory for an assignment update on Day 4 at 12:00 UTC.
Use the private intake channel for follow-up.

## Draft release note

### Security

- DRILL-01, identifier pending. Training Exporter 1.1.1 omits the private
  label. The same correction is in training revision B. Users of 1.1.0
  should disable optional export until upgraded, verify the source hash,
  then test their output. Earlier snapshots should move to the supported
  line. The next exercise update is Day 4 at 12:00 UTC.

In the rehearsal, the draft references stand in for private example records.
Actual publication requires working links to the advisory and fixed sources.

## Gaps and disposition

| Gap observed | Action and owner | Recheck |
| --- | --- | --- |
| An unreleased version heading could be mistaken for a supported release. | SB-05 now requires the release maintainer to verify the latest published minor separately. | Before determining each affected range |
| One delayed backport made a blanket fixed-version statement inaccurate. | SB-05 now requires line-specific status, workaround and a next update. | At each embargo checkpoint |
| Public contacts do not prove mailbox coverage, advisory administration rights or delivery. | The maintainer must confirm a reachable backup and an authorized requester privately. Verification must exercise delivery and correction with consenting participants. | Before release and during the [SB-52 drill](../../../../security_boundaries.md#sb-52) |
| A solo walk-through cannot approve disclosure or verify handoffs. | The maintainer and an independent reviewer must rehearse an actual handoff and record their names and decisions privately. | Before treating operational readiness as verified |
