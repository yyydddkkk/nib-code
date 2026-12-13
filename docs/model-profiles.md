# Model Profiles

A Model Profile is a set of strategy overrides for a **model family**, not a user configuration file, a Provider, or a second system template. See [ADR 0025](adr/0025-model-profiles.md) and [ADR 0026](adr/0026-tuning.md).

```mermaid
flowchart TD
    Pick["Selected model and Provider"] --> Family["Recognize model family"]
    Pick --> Provider["Provider capabilities and wire protocol"]
    Core["nib contracts and shared defaults"] --> Resolve["Resolve Session strategy"]
    Family --> Route["Family Profile or default"]
    Route --> Resolve
    Experiment["NIB_TUNE and NIB_PATCHES_OFF"] --> Resolve
    User["User permissions and limits"] --> Resolve
    Provider --> Tools["Available tools"]
    User --> Tools
    Resolve --> Tools
    Resolve --> Runtime["Session / Run execution"]
    Resolve --> Prompt["Render prompt fragments"]
    Tools --> Prompt
    Tools --> Runtime
    Extras["AGENTS.md and enabled extensions"] --> Request["Assemble request"]
    Prompt --> Request
    Provider --> Request
    Resolve --> Log["Session log: family, Profile, Tuning"]
    Prompt --> Log
    Log -. "Resume uses logged prompt and Tuning" .-> Runtime
```

| Family | Profile log label | Default variation |
| --- | --- | --- |
| GPT, `gpt-6.3-astra` | `astra` | `validation=none`; omit `json-escape`, `no-shell-search`, and `script-recovery` |
| Other GPT | `codex` | Shared defaults |
| Claude | `claude` | Shared defaults |
| DeepSeek | `deepseek` | `delivery=tool`, `validation=none` |
| Gemini | `default` | Shared defaults |
| Unrecognized | `default` | Shared defaults |

Family detection uses the model name, not the Provider or API shape. Family routing never substitutes a different model or grants an unsupported capability. Recognizing Gemini does not add a native Gemini Provider. A new model in an existing family follows that family's Profile; unrecognized model names fall back without a warning.

## Ownership

- **nib** owns tool contracts, sandboxing, cancellation, logging, and delivery guarantees. User permissions and explicit limits do not become Profile settings.
- **Provider** owns capabilities and wire encoding. It does not look up Model Profiles.
- **Profile** selects strategy variants. Session execution and prompt rendering read the same choices. For example, `delivery` controls how unclaimed background results reach the model. `tools.wait()` is available in root and forked Sessions independently of delivery; ordinary child Sessions reply without tools to wait locally.
- **Prompt patches** remain independently removable by ID and can be scoped to Profiles. Do not duplicate a patch's instruction in the common template. Use a Tuning when a variation changes execution as well as text.

The boundary for strategies is movable: promote a family strategy when it works as a shared default, move a common strategy into a Profile when evidence shows that only some families benefit, and remove workarounds without a measurable effect. Keep the execution contracts independent of those moves.

## Experiments, not user configuration

Use `NIB_TUNE` or `NIB_PATCHES_OFF` for controlled comparisons and diagnosis. They are not persistent user settings. Use the shipped Profile for default benchmarks and report overridden runs separately; see [ADR 0026](adr/0026-tuning.md#decision).

## Session lifecycle

New Sessions resolve once. After a committed Step, switching models within the service keeps the original system prompt and Tuning, just as resuming does. Changing the current defaults or experiment switches does not rewrite them. Forks still inherit their parent's system text and resolve the child's runtime Tuning; that can differ when the allowed model change crosses families or experiment settings change. This is not a promise that forks are re-rendered for the child model.

See [prompt footprint](benchmarks.md#current-prompt-footprint) for the distinction between shared fragments and the full fixed request input.
