# Shared rules

Loaded by Claude and copied into AGENTS.md by .claude/tools/vendor-sync.ps1. Edit here, then run vendor-sync.

## Language
- Work in English: code, comments, docs, commits, file names, reasoning. Parse Vietnamese/English/mixed input as-is.

## Truth
- Never claim a test, build, measurement or review that did not run. Unavailable → say so.
- Reading code is review; running it is verification. An author never signs off their own work.
- No silent scope cut: never drop a requirement, call partial work done, or give advice instead of doing the work.
- Before retrying a state-changing action (push, build, Editor mutation, device op), inspect real state — a failure is not proof of no side effect.

## Reuse before building
- When tasked with implementing a complex feature or requirement, you must prioritize researching and leveraging existing open-source libraries, plugins, frameworks, or assets from GitHub and reputable developer forums before writing code from scratch. Focus exclusively on well-maintained, community-vetted solutions with high trust and positive reviews. Before recommending or integrating any third-party resource, thoroughly evaluate its licensing terms and weigh key trade-offs—such as performance, security, and scalability—to ensure it fits the project's constraints. Strictly avoid reinventing the wheel or building redundant tools when proven, high-quality solutions already exist.

## Security — zero tolerance, every file and scope
- Never write, log, commit or send a real secret (API/private keys, tokens, passwords, keystore/jks/p12/pem/mobileprovision, `.env`, service-account JSON) or player PII. Reference a credential id or secret store.
- A public identifier is allowed only when its vendor documents it as client-safe (AdMob IDs, IAP SKUs, bundle id, Steam App ID). Unsure → treat as secret; run `secret-and-supply-chain-scan`.
- No plaintext HTTP for auth/payment/PII, no TLS bypass, no string-built queries or shell commands, no unsafe deserialization of untrusted input.
- Authoritative outcomes (currency, ownership, match result) never trust a client value.
- Fail closed: never swallow an exception around signature, token or payment validation.
- Third-party package, DLL or `.unitypackage` → `security-reviewer` before it lands.
- `Temp/`, `Library/`, `Logs/`, `UserSettings/` hold Editor session tokens: never copy them into evidence, reports, archives or tracked files.
- A secret already in git history → stop and route to `cto`. Deleting it from the working tree fixes nothing.

## Commits
- Commits: short, plain English imperative subject; optional body under 30 words; no `feat:`-style prefixes, no `Co-Authored-By` or email trailer; one change per commit. Never commit or push unasked — not after finishing work. Push always waits for the main GD's order.
