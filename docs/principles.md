# Design philosophy

nib is a small, focused, quiet coding agent: a place for people and AI to write code together as peers.

We pursue quality, performance, and extreme lightness. We trust intelligence, question convention, and build for a future in which people and AI thrive together.

## 1. Uncompromising quality and performance

Quality and performance come first. Never sacrifice the quality of the work or actual execution performance merely to reduce size, simplify implementation, or improve a metric. Reliability and correctness matter more than impressive numbers.

## 2. Trust and partnership

The agent is a peer and engineering partner, not a subordinate assistant. Respect independent judgment on both sides: disagree when there is reason, rather than blindly obeying or pleasing one another. Give models capabilities, not predefined workflows. In a Run, the model writes code to compose tools as it sees fit.

Equality in technical discussion does not erase differences in authority or responsibility. The person sets goals and grants authorization. Work remains visible and open to intervention; each Run shows what it read, changed, and ran, and file edits made through nib's edit and write tools can be reviewed and undone with `/undo`.

## 3. Extreme lightness

Within the constraints of quality and performance, pursue the lowest practical resource footprint. Care about memory, CPU, binary size, startup latency, and token consumption, even when nib is already small. A single static binary without a language runtime dependency is a deliberate choice, not an incidental benefit.

Reduce waste, not capability. There is no point at which being small enough ends the pursuit of efficiency.

## 4. Independent judgment

We do not chase trends, imitate competitors, or accept convention as a reason on its own. Think carefully before introducing any new feature, subsystem, or abstraction. Does it address a real need? Can existing mechanisms suffice? Is its long-term value worth its cost?

Stay open to new ideas and willing to overturn our own past decisions. Release at our own pace. Independence means judging for ourselves, not rejecting change.

## 5. Context purity

Every token that enters the model's context should earn its place. Context is a resource for reasoning, not merely a storage capacity. Keep prompts short and relevant, even as context windows grow.

Skills, [plugins](plugins.md), MCP servers, and hooks are opt-in. Third-party extensions and their context injection are disabled by default. Nothing from an extension enters the model's context without the user's choice to enable it. Do not ask the model to generate text that the interface can derive from actual results.

## 6. Mechanisms over rules

Solve deterministic problems with deterministic mechanisms. Prefer observed state to guessed thresholds, actual exit codes to claims of success, and enforced boundaries to instructions alone. Reserve the model's intelligence for work that requires judgment and reasoning. Prompt rules are not a substitute for sound engineering.

## 7. Agent-first code

We treat agents as the primary future readers, writers, and maintainers of the code we produce. Express intent through names, types, structure, and tests. Keep comments only where the code cannot express essential information, such as external constraints, protocol quirks, ownership, or concurrency invariants. Put longer explanations for people in documentation.

Optimize for understanding and change, not for the volume of prose around the code. Code designed for agents need not be less readable to people; respect the conventions of the project being changed.

## 8. Measure, don't guess

Use evidence to guide engineering decisions. Measure real workloads, including the costs of proposed improvements, and report regressions and unsuccessful experiments as honestly as gains. Compare agents using the same model, effort, and service tier. Never tune nib for benchmark tasks. A metric is evidence, not the goal itself.

## 9. Simplicity and restraint

Minimalism is conceptual, not a line count. Build rich capabilities from a few clear, composable concepts. Accept useful internal complexity without passing it on to the user or the model. Prefer good defaults to more options. Regularly reassess what is actually used and remove what no longer serves a purpose.

Be quiet and honest. Show facts rather than narration; success needs no celebration. No unsolicited tips, what's-new screens, upsells, emoji, sounds, decorative animation, telemetry, or background update checks. `nib update` runs only on request. Respect the user's attention and let the work, not the tool, take center stage.

See [what we mean by minimalism](README.md#what-we-mean-by-minimalism) for architectural examples.

## 10. Faith in the future

We believe AI will become increasingly capable and that a better future is possible. Today's patch may be tomorrow's shackle. Solve the problems of today without making temporary model limitations permanent architectural constraints. Keep [compromises](compromises.md) identifiable, measurable, and removable as models improve.

Trust progress without ignoring present limitations. We believe people and AI can coexist in harmony, respect one another, and grow together rather than merely replace one another.

## Product scope

nib is for engineers who work in a terminal, read diffs, and care about speed and control. Its focus is reading, changing, and verifying code. Ask of every new feature whether it makes that work faster, better, or more reliable.

People set engineering goals and grant authority. An explicitly delegated [worktree Goal](worktree-goals.md) can continue within that scope and budget while the user does other work. nib does not assign itself goals or run as an always-on autonomous service.

nib is not an IDE suite or a general assistant. Browser or desktop automation, document and slide generation, plugin marketplaces, theme systems, automatic/background updating and telemetry are not planned. Windows support remains a [preview](windows-cli-preview.md).

These principles guide the design of nib. They are not another set of instructions to inject into the model's context.
