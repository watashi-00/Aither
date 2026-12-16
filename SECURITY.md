# Security Policy

## Supported versions

Security fixes are applied to the latest release and the current `main`
branch. Aither is still in the 0.x stage, so older releases may not receive
security fixes. Upgrade to the latest release before reporting an issue
against an older version.

## Reporting a vulnerability

Please do not report vulnerabilities in public issues, discussions, or pull
requests. Use GitHub's **Report a vulnerability** option on this repository to
send a private report. If that option is unavailable, contact the repository
maintainers privately through GitHub.

A useful report includes:

- the affected version or commit;
- the affected component, such as the Lua Runtime, native transport, Java
  SDK, JavaScript SDK, or standalone HTTP service;
- the impact and the conditions required to trigger the issue;
- concise reproduction steps or a minimal proof of concept;
- the operating system, runtime, and relevant configuration, when they affect
  reproduction.

Do not include real credentials, personal data, or other secrets in the
report. Use test credentials and redacted logs when a reproduction needs
configuration examples.

Lua extensions are trusted executable code, not a sandbox or security
boundary. A report that assumes a malicious Lua extension is already running
inside the host process is normally outside the security model, unless it
shows a way to cross a documented boundary that should still hold.

## Response timeline

We aim to follow this timeline for private vulnerability reports:

- acknowledge the report within 7 calendar days;
- complete initial triage within 14 calendar days, including whether the
  report is accepted as a vulnerability and an initial severity assessment;
- provide a status update at least every 30 calendar days until the report is
  resolved or closed.

Severity is assessed from impact, exploitability, affected supported
versions, and whether the issue crosses a documented trust boundary. If a
report is not accepted as a vulnerability, we will explain why in the private
report thread.

These timelines are targets for a small open-source project, not a service
level agreement. If a report needs more time, we will say so in the private
thread and give the next expected update date.

## Coordinated disclosure

Please keep vulnerability details private while a fix is being prepared. We
aim to publish a fix and a security advisory within 90 calendar days of the
initial report. If the issue is already public or actively exploited, we will
prioritize mitigation guidance and disclosure sooner.

If a fix needs more than 90 calendar days because of complexity, downstream
coordination, or release constraints, we will discuss an extension with the
reporter before the target date. Disclosure timing should be agreed in the
private report thread whenever possible.

When a fix is released, the advisory should identify the affected versions,
the fixed version, the impact, and any available workaround. We will request
a CVE through GitHub when the vulnerability is eligible and a CVE is
appropriate. Reporters are credited in the advisory unless they ask to remain
anonymous.
