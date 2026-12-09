# Agent Office — backlog proposal

**Status:** Backlog / idea only. Not implemented, scheduled, or approved for development.

## Idea

Offer an optional pixel-art office view of the Copilot CLI sessions and sub-agents already observed by Agentic Watcher. The view would be an alternative presentation of the existing session tree, not a new agent orchestrator or a replacement for the current interface.

Pixel Crew's combination of agent cards and a professional view, and Star Office UI's animated office, are inspirations:

- [Pixel Crew](https://github.com/juinwei7/Pixel-Crew)
- [Star Office UI](https://github.com/ringhyacinth/Star-Office-UI)

No integration with either project is assumed.

## Multiple main sessions

The proposed default is **one room per main session**, with its observed sub-agents belonging to that room. A compact, scrollable room list or tabs would let the user select a session. Render only the selected room's characters to avoid crowding and unnecessary animation when many sessions exist.

For example:

```text
Sessions                         Selected room: Refactor
  Refactor     3 agents    >     Main session    [observed status]
  Tests        5 agents          Coder           [observed status]
  Research     2 agents          Reviewer        [observed status]
  Earlier sessions ...           Tester          [observed status]
```

This is a conceptual sketch, not a final layout. If a room itself has many agents, use a bounded visible area and a scrollable or paginated list; clearly indicate hidden items and provide access to every observed agent. Do not silently drop agents or create a misleading total.

## Candidate experience

- Open the office on demand; keep the existing session tree and token views available.
- Show a main-session character and its sub-agents in the selected room, with readable names and status labels independent of animation or color.
- Select a character to inspect its existing session or agent details. A failed or conflicting invocation should remain discoverable rather than being hidden among completed agents.
- Make room selection understandable using the available session title and a fallback identifier. Offer a way to find earlier sessions and distinguish sessions with similar names.
- Respect Reduce Motion and provide a non-animated, keyboard-accessible alternative.

## Data and trust boundaries

- Use the existing Watcher snapshots and session-to-invocation associations. The office is a visual projection, not a second collector or a separate source of token or cost totals.
- Preserve observed-state semantics: “open” or a follow-up signal does **not** prove a process is running. Distinguish missing, incomplete, stale or conflicting evidence instead of inventing working/idle states.
- Keep each sub-agent in its observed main session. Do not infer relationships from names, visual position or timing.
- Preserve existing privacy and coverage indicators. Session titles and task excerpts may be sensitive on screen; the new view must not introduce network access or persist new personal data by default.
- Keep existing cost and token labels unchanged; the visual treatment must not imply a causal saving or that missing data is zero.

See the current [session and sub-agent semantics](../macos/CopilotAgentsMonitoring/README.md#sessions-and-sub-agents), [coverage](../macos/CopilotAgentsMonitoring/README.md#coverage), and [persistence and privacy](../macos/CopilotAgentsMonitoring/README.md#persistence-and-privacy).

## Candidate delivery steps

1. Agree on scope, session navigation, status vocabulary, visual style and accessibility requirements.
2. Prototype a native view with synthetic snapshots, including many sessions, many agents, duplicate names, failures and incomplete evidence.
3. Design bounded rendering and verify performance, keyboard access, Reduce Motion and behavior on small displays.
4. Connect the approved view to existing snapshots and details without changing collection, accounting or storage.
5. Test grouping and state semantics with synthetic data; separately validate the real macOS interface and document remaining limitations.

These are possible future steps, not an implementation commitment. Any implementation needs its own design, review and test approval.

## Open decisions

- Should the office live inside the menu-bar popover or in a separate window?
- Should selection follow the most recently observed session, or remain fixed until the user changes it?
- How should large rooms, completed agents and long-lived history be presented?
- Which visual states can be justified by existing evidence without implying live process status?
- What performance budget, accessibility requirements and animation controls should apply?
- What original artwork and animation style should be used?

## Licensing

Use original or separately verified, appropriately licensed art. Star Office UI's [license](https://github.com/ringhyacinth/Star-Office-UI/blob/f29c107e9728a72f2635f10b4e8203b29b37221d/LICENSE) distinguishes MIT-licensed code from non-commercial art assets. Pixel Crew's [repository license](https://github.com/juinwei7/Pixel-Crew/blob/4c9d8d878a01d400ab59039372f39fbe9113947d/LICENSE) is MIT; verify individual asset rights and preserve required notices before any reuse. Inspiration does not itself grant permission to copy assets.
