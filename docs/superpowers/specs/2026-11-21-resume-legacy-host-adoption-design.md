# Resume legacy Host adoption

The 0.1.17 update review could start a managed Host before it checked whether one was selected. Legacy adoption then published its sentinel, but the running target held the catalogue lock and prevented import. The Settings view offered no way to resume, and connection reconciliation interpreted the adoption gate as a missing update review.

## Recovery

Settings offers **Continue Legacy Host Adoption…** while a durable adoption is pending. The desktop reuses the registered target named by that adoption and verifies its published bundle, including when the installed desktop ships a different build key. The original source lock and the existing archive, sentinel and import checks continue to govern the transaction.

Before importing into a running target, confirm that the durable adoption still holds the allocation gate and resolve the target's executing generation. Send the existing idle-stop RPC on the connection whose handshake matches that identity. The Host refuses if it has work or attachments. Wait for the original lock identities to become idle and acquire them before touching the target catalogue. Resume uses the existing import marker and commits routes once.

After import, the new bundled Host can activate through the usual approval and readiness checks. If it is unavailable and no Host is selected, use the original authenticated target after its own readiness checks. An already approved managed Host can start after a clean idle stop through its build-qualified launchd service. Selecting a different Host for new terminals still requires the normal activation checks.

## Prevention and presentation

Review preparation requires an active managed selection before staging or starting its target. Connection reconciliation protects an adoption's target from retirement. The desktop retains the catalogue subscription during pending adoption so a later selection can populate the sidebar and health status in the same app process.

An unsuccessful check leaves the archive and durable adoption recoverable. The implementation uses the existing schema, wire operation, service registration rules, and explicit user action.
