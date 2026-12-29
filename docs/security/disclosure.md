# Coordinated disclosure policy

[SB-05](../security_boundaries.md#sb-05) governs private handling. The
[security policy](../../SECURITY.md) is authoritative for addresses and
supported versions. Keep the private case log and working material outside
this repository. Only publish the agreed advisory, release notes and safe
regression evidence after the embargo lifts.

## Intake

Send a private message to either
[reporting address](../../SECURITY.md#reporting-a-vulnerability). Include the
revision, target, affected feature and settings, minimum reproduction,
observed and expected results, impact, preconditions and any mitigation.
Remove credentials, keys, tokens, customer data and identifying logs. Ask
for a private transfer method before sharing sensitive material. Keep
undisclosed reports out of public issues, pull requests and CI artifacts.

The receiving maintainer becomes the coordinator until another maintainer
acknowledges a handoff in the case log. Assign a private reference, record
the UTC receipt time, contact preference, requested credit and any existing
CVE or disclosure deadline. Acknowledge privately, confirm the scope
under investigation, ask for missing details and agree on the next update.
Record the backup contact and next review time. Acknowledgement and updates
depend on severity and availability. There is no fixed response SLA.

## Triage and embargo

1. The coordinator restricts access to the reporter, maintainers and named
   responders who need the material. Invite the domain owner from the
   [register](../security_boundaries.md) and an independent reviewer.
   Confirm safe handling with any affected dependency maintainer through
   their private reporting channel. Observe the [fork policy](../dependency_forks.md).
2. The domain owner confirms the affected revision in isolation. Record
   preconditions, affected and unaffected versions, enabled modules, reachable
   public APIs, impact and confidence. Treat uncertain ranges as under
   investigation. For a duplicate, link private records and reuse any
   existing identifier. For a non-issue, explain the decision to the reporter
   and retain a way to reopen on new evidence.
3. Prioritize credible active harm and broad unauthorized access immediately.
   Classify impact on confidentiality, integrity and availability. Record
   reachability, required privileges, user action and the reason for the
   priority. If scored, publish both the vector and score using the
   [FIRST CVSS 4.0 specification](https://www.first.org/cvss/v4.0/specification-document).
   Use its qualitative bands. Record operational urgency separately, especially
   when a mitigation exists only for some deployments.
4. Agree privately on an embargo end in UTC, an update cadence and an owner
   for each blocked release line. Revisit the plan at each checkpoint,
   before any agreed deadline, and immediately on suspected public exposure,
   active harm, or a delayed fix. Record the reason for a change and notify
   the reporter and affected coordinators privately. Escalate missed
   checkpoints to the backup maintainer. Silence never grants publication
   approval. If waiting would increase harm, the approving maintainer may
   authorize a limited warning with affected scope, mitigation and the next
   update while a fix is pending.

## Fixes and backports

The domain owner records a failing regression in a restricted workspace,
applies a minimal correction, reruns the regression and the applicable
[release checks](../../CI_CD_PIPELINE.md#release-checklist), and records
the tested commit, platform and skips for each affected line. Keep draft
commits, logs, patch names, test fixtures and CI output private until
disclosure. The reviewer independently checks behavior, compatibility,
bounds, evidence and the proposed public text.

Evaluate the development revision and latest released minor independently.
The release maintainer prepares a patch for each affected supported line.
If a line is unaffected, record why. For a pending backport publish the
remaining exposure, workaround, responsible maintainer and next update.
Identify the latest released line from published releases, never from an
unreleased changelog heading. Older releases, snapshots and unsupported raw
internals have no backport commitment. Give consumers an upgrade path.

## CVE and approval

The coordinator checks for an existing assignment and determines which CVE
Numbering Authority covers the affected component. Only a maintainer
designated by the coordinator with advisory administration permission may
request a CVE on the project's behalf. Use a private draft
[repository security advisory](https://docs.github.com/en/code-security/concepts/vulnerability-reporting-and-management/repository-security-advisories)
when GitHub covers the project. Otherwise coordinate with the responsible
authority and attach its assignment. For a dependency, first coordinate
ownership with its issuer. Avoid duplicate requests. Record the request,
authority, decision and identifier or reason for no request. A pending ID
must not delay a protective update. Correct all public references when
the identifier arrives.

The release maintainer approves disclosure after reviewing the domain and
independent review records, fixed commits or warning plan, supported-line
matrix, consumer guidance, reporter preference, timing and release gates.
Record the approver's name and UTC decision privately. Only the maintainer
publishes the coordinated announcement. Test completion alone grants no
authority to publish.

## Notification and follow-up

At the approved time publish the advisory, link it from the source release
notes and changelog, and notify the reporter and known affected downstream
contacts through the agreed channels. Include an explicit version range,
fixed versions or pending status, mitigations and upgrade instructions.
Credit reporters only in the form they explicitly requested and approved.
Omit identities by default. Keep private reproductions and raw logs private.

Verify public links, version ranges, source hashes and the actual availability
of each claimed fix. Record delivery and failures, retry through a confirmed
contact and schedule a dated follow-up. Monitor regressions and new reports,
amend the same advisory for corrections or later backports, and notify
consumers again. Reopen affected register rows when evidence changes.
[SB-52](../security_boundaries.md#sb-52) tracks the full drill and
[SB-54](../security_boundaries.md#sb-54) tracks ongoing review.

## Advisory template

```text
Title and publication time (UTC)
Advisory URL, CVE identifier or assignment status, last update
Affected project, public surface, platforms, feature flags and preconditions
Affected revisions and unaffected lines
Impact, severity rationale, CVSS version/vector/score if assessed
Fixed versions and verified source links per supported line
Pending fixes, mitigation, limitations, upgrade and verification steps
Next update (UTC) and private contact
Credit exactly as approved, otherwise omit
```

## Release note template

```text
### Security

- [Advisory title](advisory URL) (CVE or assignment status)
- Affected versions, required settings and impact
- Fixed in this source release, with verification instructions
- Other supported lines, pending fixes, temporary mitigation and next update
- Approved credit if requested
```

A release with no coordinated advisory should identify the scope of its
security work without implying that all outstanding boundaries are closed.
