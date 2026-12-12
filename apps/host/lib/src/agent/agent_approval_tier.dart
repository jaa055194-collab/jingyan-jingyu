/// Wire mapping for the `approval_requested` run event.
///
/// The host keeps the harness tier names (`read`/`write`/`exec`) internally
/// and in the persisted `agent_approvals` row: the table CHECK constraint and
/// the broker's always-persistence rule (`tier == 'read'`) depend on them.
/// Only the event payload carries the client tier vocabulary:
///
/// - `read` -> `read`
/// - `write` -> `write`
/// - `exec` -> `external` for MCP tools (tool name starts with `mcp__`),
///   `execute` for every other exec-tier tool such as `bash`
///
/// An unknown harness tier maps to the most restrictive client tier so an
/// event never carries a name the client cannot parse.
String clientApprovalTier(String harnessTier, String toolName) =>
    switch (harnessTier) {
      'read' => 'read',
      'write' => 'write',
      'exec' => toolName.startsWith('mcp__') ? 'external' : 'execute',
      _ => 'execute',
    };
