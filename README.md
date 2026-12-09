# jido_gralkor

Drop-in long-term memory for a [Jido](https://hex.pm/packages/jido) agent. One Hex package: the Jido plugin and ReAct tools on top of an embedded Gralkor memory adapter — Graphiti driven directly from the BEAM via [Pythonx](https://github.com/livebook-dev/pythonx), with no separate Gralkor service to deploy. Storage uses either an embedded FalkorDB child or a remote FalkorDB deployment.

You write your agent's prompt, model, and business tools. `jido_gralkor` covers session identity, recall, the `memory_search` / `memory_add` ReAct tools, a small helper that pins `tool_choice` to `memory_search` on the first ReAct iteration so the agent itself authors its memory queries, **Destinations** for named graphs, **Lenses** for ingestion, and **Reflections** for consumer-invoked synthesis.

This is the canonical home for new Gralkor development: Gralkor is Jido-first. As of `3.0.0` the former `:gralkor_ex` Hex package is folded into this one, and the legacy `:gralkor` and `:gralkor_ex` packages direct consumers here. The package contains the whole memory stack, including the personal-memory API below. Since `18.0.0` it captures no conversations: keep your own chat record and remember it through `Gralkor.Client.ingest/2` with a Lens (see [Remembering conversations](#remembering-conversations)).

## Install

```elixir
def deps do
  [
    {:jido_gralkor, "~> 20.0"}
  ]
end
```

Then fetch:

```bash
mix deps.get
```

The package requires Elixir `~> 1.18` and has runtime dependencies on `:jido`, `:jido_ai`, `:pythonx`, and `:jason`. On the first native-runtime boot, Pythonx materialises a managed Python 3.12 environment with `graphiti-core` and `falkordblite`; consumers do not install Python themselves, but the boot needs package-download access and a writable cache.

## Required configuration

Four things the consumer must set up.

**1. A FalkorDB backend.** Graphiti runs in-process via Pythonx and connects to FalkorDB either as an embedded `falkordblite` child or over the network. Pick one:

```bash
# Embedded — falkordblite spawns a redis-server grandchild under this dir
export GRALKOR_DATA_DIR=/var/lib/<your-app>/gralkor   # writable
export GOOGLE_API_KEY=...                             # the default LLM and embedder are Google
```

Native Graphiti supports `google:` and `openai:` models, and each role picks
its provider independently. `GRALKOR_LLM_MODEL` selects the LLM (default
`google:gemini-3.1-flash-lite`) and `GRALKOR_EMBEDDER_MODEL` selects the
embedder (default `google:gemini-embedding-2-preview`). `GRALKOR_RERANKER_MODEL`
optionally selects the cross-encoder/reranker; unset, reranking uses the LLM's
provider with Graphiti's own default reranker model.

Mixing roles is supported. An OpenAI LLM with a Google embedder builds an
OpenAI LLM client, an OpenAI reranker, and a Google embedder:

```bash
export GRALKOR_LLM_MODEL=openai:gpt-4.1-mini
export GRALKOR_EMBEDDER_MODEL=google:gemini-embedding-2-preview
export OPENAI_API_KEY=...   # the llm role selected openai
export GOOGLE_API_KEY=...   # the embedder role selected google
```

Set only the credential(s) for the providers your specs actually select — the
LLM, the embedder, the reranker, and every LLM route: an all-Google
configuration needs `GOOGLE_API_KEY` alone, an all-OpenAI one needs
`OPENAI_API_KEY` alone. Startup raises `ArgumentError` before any inference
client is constructed when a spec names a provider outside `:openai` /
`:google` (naming every spec and the supported providers), when a tuning
setting is configured for a model whose provider does not accept it (naming the
setting and the provider), or when the credential for a provider a spec selects
is missing or blank (naming the variable and the role: `"llm"`, `"embedder"`,
`"reranker"`, or `llm route "<key>"`). Nothing checks that an LLM and an
embedder from different providers are otherwise compatible — embedding
dimensions and the like are yours to keep consistent.

Every other inference setting is optional: unset (or blank) means Graphiti's
own default, set means your value, and you may set a value equal to the default
explicitly. See [Environment variables](#environment-variables).

**Prompt routes.** `GRALKOR_LLM_ROUTES` runs chosen Graphiti prompts on other
models. It is a JSON object keyed by a prompt group (`extract_nodes`,
`dedupe_nodes`, `extract_edges`, `extract_nodes_and_edges`, `dedupe_edges`,
`summarize_nodes`, `summarize_sagas`, `eval`) or a group-qualified prompt name
from graphiti-core 0.31.2's `PromptName` (for example
`extract_edges.extract_timestamps`). Each value carries a required `"model"`
(`"provider:model"`) and optional tuning: `max_tokens` (positive integer),
`temperature` (number), `reasoning` and `verbosity` (OpenAI only), and
`thinking_budget` (Google only, an integer of at least -1: `0` turns
thinking off, `-1` asks for a dynamic budget). A prompt-level route wins
over its group's route; every unrouted prompt runs on `GRALKOR_LLM_MODEL`.
Routes sharing a provider and tuning share one client, and a route's tuning
applies only to the prompts it routes.

```bash
export GRALKOR_LLM_MODEL=openai:gpt-6-luna
export GRALKOR_LLM_ROUTES='{
  "extract_edges": {"model": "google:gemini-3-flash-preview", "thinking_budget": 1024},
  "extract_edges.extract_timestamps": {"model": "openai:gpt-6-luna", "reasoning": "low"}
}'
```

With routes configured Graphiti's `model_size` no longer selects a small model:
route lightweight prompts to a smaller model explicitly. Without routes Graphiti
keeps its own main/small split and its default small model.

```elixir
# Remote — point at a managed FalkorDB. config/runtime.exs
config :jido_gralkor,
  falkordb: [
    host: System.fetch_env!("FALKORDB_HOST"),
    port: String.to_integer(System.fetch_env!("FALKORDB_PORT")),
    username: System.get_env("FALKORDB_USERNAME"),
    password: System.get_env("FALKORDB_PASSWORD"),
    ssl: System.get_env("FALKORDB_SSL") == "true"
  ]
```

Remote wins when both are set. `:ssl` defaults to `false`; set `true` for FalkorDB Cloud or any TLS-fronted endpoint. Misconfigured `:falkordb` (non-keyword, missing host/port, blank host, non-positive port) raises `ArgumentError` at app start.

Embedded runtimes admit one `add_episode` mutation at a time through their shared local connection while searches remain concurrent. The remote backend retains concurrent writes. To allow a long embedded query more than the 60-second default read timeout, configure the timeout in milliseconds:

```elixir
config :jido_gralkor,
  embedded_falkordb_socket_timeout_ms: 120_000
```

The setting is passed to the embedded Redis client as `socket_timeout`; it is ignored by remote FalkorDB. A zero, negative, or non-integer value raises `ArgumentError` when the embedded runtime starts.

Two settings bound how long a graph operation can wait:

```elixir
config :jido_gralkor,
  remote_falkordb_socket_timeout_ms: 60_000,
  graph_operation_deadline_ms: 1_800_000
```

`:remote_falkordb_socket_timeout_ms` limits how long the remote client waits on its socket. `:graph_operation_deadline_ms` limits one whole call into the graph library, inference included, so set it above your longest healthy episode write. Expiring either one makes `GraphitiPool.add_episode/6` and `Client.ingest/2` return `{:error, :timeout}`, cancels the outstanding work, and logs the stage that timed out. A zero, negative, or non-integer value raises `ArgumentError` at startup; the socket timeout is validated only when the remote runtime starts. A FalkorDB deadlocked by a write stays locked until it restarts, so retries also time out until then. The deadline is enforced where the graph work runs, so it cancels the work even when the caller has exited. A graph operation waiting on FalkorDB or a model provider does not occupy the embedded interpreter, so searches keep completing however many episode writes are waiting. Every search query also carries FalkorDB's query timeout, nine tenths of the socket timeout, so FalkorDB stops a search query that runs that long and the search returns `{:error, {:python, "ResponseError: Query timed out"}}`; FalkorDB counts it from when the query starts running, not from when it is queued. Writes carry no query timeout. Neither FalkorDB client sends a query again: a query that runs past the socket timeout reaches FalkorDB once and returns `{:error, :timeout}`, and one whose connection closes under it returns the connection error, so whether to retry is your decision. Gralkor itself tries again only a graph's index building, described below.

FalkorDB 4.x crashes on an exact-match lookup for a value that is a stopword of the label's full-text index ([FalkorDB#3348](https://github.com/FalkorDB/FalkorDB/issues/3348)), so Gralkor builds its FalkorDB full-text indexes without a stopword list. Search is unaffected, because stopwords are already removed from every full-text query. On the first start after upgrading to 16.1.1, each graph whose indexes were built with stopwords has the indexes on those labels dropped and recreated when the graph is first used, and Gralkor logs `[gralkor] full-text indexes rebuilt without stopwords (FalkorDB #3348) — labels: …`. FalkorDB repopulates them in the background; until it finishes, full-text search on that graph returns fewer matches. Later starts change nothing.

Fact and entity similarity searches use FalkorDB vector indexes. The first time each graph is used (and on `GraphitiPool.build_indices/1`), Gralkor creates a cosine vector index over fact embeddings and one over entity name embeddings at the embedder's dimension (`GRALKOR_EMBEDDER_DIMENSION`, else 1,024) and logs `[gralkor] vector indexes created — graph: … indexes: … dimension: …`. When any query of a graph's index building fails in the FalkorDB client (the query fails or times out, its connection drops, or FalkorDB answers that it is loading), Gralkor runs the graph's whole index building again after 1, 2, then 4 seconds: four tries in all, wherever each one fails. A later try redoes only what is still missing: it leaves existing indexes alone, replaces only stopword lists still in place, records writers only where they are still missing, and creates only the vector indexes the graph still lacks, so none is created twice. A later try that succeeds logs `[gralkor] index building succeeded on try N — graph: …`. When all four tries fail, the graph keeps what no try built (the full comparison, when that includes a vector index) until `GraphitiPool.build_indices/1` (the `memory_build_indices` action) runs or the application restarts: the first use of the graph logs the non-fatal warning `[gralkor] build_indices_and_constraints failed (non-fatal): graph …: building the indexes failed (tries: 4, last failure: …)`, and `build_indices/1` returns `{:error, {:vector_indexes, message}}` with that text after building every other graph. A try ends at its first failing query. A query that FalkorDB refuses, or answers that it is loading, fails at once, so a FalkorDB that refuses connections or answers `LOADING` all along uses up the four tries in about 7 seconds. A query that FalkorDB accepts and does not answer fails at the socket timeout, so a FalkorDB that answers nothing holds the tries for up to about four socket timeouts and 7 seconds (about four minutes at the default 60 seconds). So the tries cover a short stall, and a restart that stops refusing connections and answering `LOADING` within about 7 seconds. They do not cover a restart that refuses connections or answers `LOADING` for longer than that, or a reload that answers nothing for longer than the tries last. At a graph's first use the tries and their waits run inside the pool process, so the first use of every other graph and every episode write on any graph wait behind them. `GraphitiPool.build_indices/1` runs the tries in its caller, one graph after another, so against a FalkorDB that answers nothing it can take that span once for each graph. FalkorDB builds the indexes in the background; until each is built, searches compare every stored embedding as before, and once it is built they read their nearest candidates from it, falling back to the full comparison when too few candidates pass the search's filters or what they would keep lies far down the candidates, where the index ranks least exactly. A search also falls back when the index has been dropped. After `DROP VECTOR INDEX` FalkorDB keeps listing the index as built, and keeps answering from it, until the drop finishes in the background (on a graph of 127,000 facts and 48,000 entities, 45 seconds for the fact index and 15 for the entity index); a search that asks it just as the drop finishes, or after the search read that it was built, is refused and compares every stored embedding instead. Any other failure of the index lookup still fails the search. FalkorDB 4.x answers two lookups that run at the same time on one vector index with wrong results, one fact or entity repeated in place of others, or some missing (FalkorDB issue #2848, fixed only in FalkorDB 6.0.x). So Gralkor sends one lookup at a time to each vector index of each graph; lookups on other indexes and graphs, and every other query, do not wait. And when the candidates a lookup returns hold a fact or entity twice, the search compares every stored embedding instead and logs `[gralkor] vector lookup gave a repeated record, answered by the exact query — graph: … procedure: …`. Another application or script sending lookups to the same FalkorDB can still disturb Gralkor's, and so can a lookup Gralkor gave up on that FalkorDB is still running; the repeat check recognises most such results, not all. On a graph of 127,000 facts and 48,000 entities, an episode write's 20 duplicate-entity lookups took 0.3 seconds instead of 0.07, and its 20 invalidation lookups 0.45 instead of 0.1. Plan for three costs. While FalkorDB builds a new index over an existing graph it answers nothing else, on any graph, for moments at a time: a graph of 127,000 facts and 48,000 entities took about five minutes on a laptop, with queries waiting up to 14 seconds at a time. And after every restart FalkorDB rebuilds all vector indexes before it answers a query: that graph took 326 seconds to load instead of 6. Meanwhile a query gets `LOADING` while FalkorDB reads its dump, then no answer until the rebuild ends, so it fails at the socket timeout. And every write to an entity or fact re-indexes its vector while other graphs wait: re-saving one episode's entities and facts took 54 ms instead of 9 on that graph. An existing vector index over those embeddings at another dimension or similarity is never replaced: building the graph's indexes fails naming it and the `DROP VECTOR INDEX` statement that removes it, and a search finding it built fails the same way.

**2. In-memory client in tests.** Swap the adapter for the in-memory twin:

```elixir
# config/test.exs
config :jido_gralkor,
  client: Gralkor.Client.InMemory,
  destination_storage: Gralkor.Destination.Storage.InMemory,
  lens_storage: Gralkor.Lens.Storage.InMemory
```

Start the in-memory client twin once in `test/test_helper.exs`:

```elixir
{:ok, _} = Gralkor.Client.InMemory.start_link()
ExUnit.start()
```

Lens tests should also start a fresh storage process in setup so state is isolated:

```elixir
setup do
  start_supervised!(Gralkor.Lens.Storage.InMemory)
  start_supervised!(Gralkor.Destination.Storage.InMemory)
  :ok
end
```

When the client and storage layers use these in-memory adapters, the native supervision tree (Pythonx → GraphitiPool) does not start and Lens or Reflection storage calls do not reach Graphiti. No FalkorDB backend is required.

**3. `Jido.Thread.Plugin` on your `use Jido` supervisor.** The plugin reads `session_id` from `agent.state[:__thread__].id`, so the thread plugin must be active:

```elixir
defmodule MyApp.Jido do
  use Jido,
    otp_app: :my_app,
    default_plugins: [Jido.Thread.Plugin, Jido.Identity.Plugin]
end
```

`:jido_gralkor` auto-supervises its shared storage runtime (Python → GraphitiPool) when a FalkorDB backend is configured — no separate `Gralkor.Server` to wire into your supervision tree, and no readiness gate to add. Each `JidoGralkor.Plugin` also contributes one linked `JidoGralkor.Runtime` child beneath its consuming `Jido.AgentServer`; that child owns the agent's domain configuration and admitted Reflection work. On graceful application shutdown GraphitiPool closes its backend connection and stops the embedded FalkorDB server it owns.

## Configuration reference

Everything `:jido_gralkor` reads, in one place. Nothing else is configurable — Python, the venv, and the Graphiti client are internal concerns with no consumer-facing knobs.

### Application environment (`config :jido_gralkor, …`)

| Key | Type | Default | What it does |
| --- | --- | --- | --- |
| `:falkordb` | keyword: `:host`, `:port`, optional `:username`, `:password`, `:ssl` | unset | Remote FalkorDB connection. Wins over the embedded backend when both are set. `:ssl` defaults to `false`. Invalid shape raises `ArgumentError` at app start. See [Required configuration](#required-configuration). |
| `:embedded_falkordb_socket_timeout_ms` | positive integer | `60_000` | Socket read timeout and maximum wait for a free connection in the embedded FalkorDB pool. Defaults to a 100-connection pool. Ignored by remote FalkorDB. Invalid values raise `ArgumentError` when the embedded runtime starts. |
| `:remote_falkordb_socket_timeout_ms` | positive integer | `60_000` | Socket timeout for the remote FalkorDB connection, converted to seconds for `FalkorDB`. Ignored by embedded FalkorDB. |
| `:graph_operation_deadline_ms` | positive integer | `1_800_000` | Deadline for one call into the graph library, inference included. On expiry the call is cancelled and returns `{:error, :timeout}`. |
| `:client` | module implementing `Gralkor.Client` | `Gralkor.Client.Native` | The adapter. Set to `Gralkor.Client.InMemory` in tests; that value also suppresses the native supervision tree (Pythonx → GraphitiPool). |
| `:lens_storage` | module | `Gralkor.Lens.Storage.Graphiti` | Physical storage behind `Gralkor.Lens.Store`. Set to `Gralkor.Lens.Storage.InMemory` in tests — pinning `:client` alone does **not** intercept `Client.ingest/1`, `replace/1`, or `search/1`. |
| `:destination_storage` | module implementing `Gralkor.Destination.Storage` | `Gralkor.Destination.Storage.Graphiti` | The single memory boundary behind `Client.search/1` and Reflection Destination outputs. Artefact writes create-or-confirm by stable `artefact.id`. Set to `Gralkor.Destination.Storage.InMemory` in tests. |
| `:destinations` | list of Destination definitions | `[]` | Application compatibility registry for direct client calls without an AgentServer target. Mounted agents use their own `:runtime_config`. |
| `:lenses` | list of Lens definitions | `[]` | Application compatibility registry for direct client calls without an AgentServer target. A retained `:write` field raises with migration guidance. |
| `:recall_deadline_ms` | positive integer | `12_000` | Wall-clock budget for a whole recall search and presentation. On expiry the recall task is killed and `recall/4` returns `{:error, :recall_deadline_expired}`. |
| `:test` | boolean | `false` | Verbose diagnostic logging: recall queries and returned facts are written to the log. Debugging aid — leave it off in production, where it would log memory contents. |

```elixir
# config/runtime.exs — everything optional, shown with its default
config :jido_gralkor,
  embedded_falkordb_socket_timeout_ms: 60_000,
  remote_falkordb_socket_timeout_ms: 60_000,
  graph_operation_deadline_ms: 1_800_000,
  recall_deadline_ms: 12_000
```

Mounted-agent Destinations, Lenses, and Reflections come only from each plugin mount's `:runtime_config`, described below. Legacy direct client arities retain application-environment Destination and Lens registries as compatibility surfaces, but mounted agents never fall back to them. `:destination_storage` remains the single storage boundary for both search and Reflection output.

The retired `:reflection_storage` setting causes startup to fail. Configure `:destination_storage` for artefact persistence and declare each Reflection's Destination output in the agent's `:runtime_config`.

Direct memory addition and the explicitly selected packaged `personal-chat` Lens use `Gralkor.DefaultOntology`. Neither requires consumer ontology configuration. The Lens targets the private `personal` Destination. Direct memory addition does not select a Lens or claim Lens authorship. Application-specific extraction schemas belong on Lenses or Reflection outputs.

`recall/4` presents the memories returned by memory search in the same format as `memory_search`, inside an untrusted memory block. Recall makes no second inference call: the consuming agent decides how to interpret the returned memory with its own model.

### Remembering conversations

jido_gralkor captures no conversations (removed in `18.0.0`). Keep your own chat record, render the turns you want remembered with `Gralkor.Distill.format_transcript/3`, and ingest the transcript through a Lens on the agent's runtime. The packaged `personal-chat` Lens writes it into the operator's private `personal` Destination:

```elixir
transcript =
  Gralkor.Distill.format_transcript(
    [[Gralkor.Message.new("user", "Remember the release decision.")]],
    "Susu",
    "Eli"
  )

:ok =
  Gralkor.Client.ingest(agent_server, %Gralkor.Ingest{
    id: "chat-1:turn-42",
    operator_id: "dashboard:account-id",
    lens: "personal-chat",
    source_kind: :conversation,
    content: transcript,
    source_description: "chat",
    reference_time: ~U[2026-11-10 14:32:00Z]
  })
```

Choose a replay-stable `id` (for example the newest remembered turn's id) so a retried ingestion keeps its identity. Your application decides when a conversation is remembered. The optional `reference_time` is the `DateTime` the content tells of, such as when the conversation took place. Every episode the Lens stores is dated by it, and the graph resolves relative dates in the content ("yesterday", "last week") against it. Without it, an episode is dated by the time it is written. Any value that is not a `DateTime` raises `ArgumentError` before the Lens's ingestion process runs.

### Personal memory migration

The `11.0.0` API uses the `personal` Destination and `personal-chat` Lens. For upgrades from 10.x, follow [PERSONAL_MEMORY_MIGRATION.md](PERSONAL_MEMORY_MIGRATION.md) before deploying the new consumer configuration.

`Client.personal_graph_id/1` resolves the private graph for the same identifier. The deprecated `operator_graph_id/1` helper delegates to that corrected resolution. Do not pass a resolved graph as `operator_id`.

Migrate configuration references from Destination `operator` to `personal` and selected Lens `operator` to `personal-chat`. Keep identifiers and historical provenance unchanged. This API/configuration change does not move stored graphs: follow [the graph and Phil migration runbook](PERSONAL_MEMORY_MIGRATION.md) for dry-run manifests, quiescent copying, interrupted-run recovery, verification, and rollback on isolated copies before an authorized live cutover.

Migration journals bind operations to the recorded endpoint identity. Recovery at a different endpoint requires an explicit rebind, quiescence evidence, and matching graph inventories. Migration connections have finite connect/read timeouts and no automatic retries; an uncertain copy retains its journal for validated recovery or guarded rollback.

### Environment variables

| Variable | Default | What it does |
| --- | --- | --- |
| `GRALKOR_DATA_DIR` | unset | Writable directory for the embedded `falkordblite` backend (it spawns a `redis-server` grandchild there). Ignored when `:falkordb` is configured. A blank or whitespace-only value counts as unset. With neither set, no native runtime starts. |
| `GOOGLE_API_KEY` / `OPENAI_API_KEY` | — | Provider credentials for Graphiti's Python-side clients. Which ones you need follow from the model specs: `GRALKOR_LLM_MODEL`, `GRALKOR_EMBEDDER_MODEL`, `GRALKOR_RERANKER_MODEL`, and every `GRALKOR_LLM_ROUTES` model each select a provider, and only a selected provider needs its key. When the native runtime starts, a missing or blank key for a selected provider raises `ArgumentError` before any inference client is constructed, naming the variable and the role (`"llm"`, `"embedder"`, `"reranker"`, or `llm route "<key>"`). |
| `GRALKOR_LLM_MODEL` | `google:gemini-3.1-flash-lite` | `"provider:model"` spec for the Graphiti LLM, which runs every prompt no route claims. `google:` and `openai:` are supported; another provider raises at native startup, naming every spec and the supported providers. |
| `GRALKOR_LLM_ROUTES` | unset (no routes) | JSON object routing Graphiti prompt groups or group-qualified prompts to their own models and tuning (see [Prompt routes](#required-configuration)). Without routes Graphiti receives the LLM client alone and keeps its own small-model choice. An unknown key or field, a malformed model, or an unparsable tuning value raises at startup naming the key, field, and value. |
| `GRALKOR_LLM_TEMPERATURE` | Graphiti's default | Sampling temperature (a number) for the `GRALKOR_LLM_MODEL` client. Graphiti omits temperature for OpenAI reasoning models. |
| `GRALKOR_LLM_MAX_TOKENS` | Graphiti's default | Positive integer: the `GRALKOR_LLM_MODEL` client's response token limit when a prompt sets none. |
| `GRALKOR_LLM_REASONING` | Graphiti's default (`auto`, which sends `none` for GPT-5.1 and later) | OpenAI reasoning effort for the `GRALKOR_LLM_MODEL` client. OpenAI only. |
| `GRALKOR_LLM_VERBOSITY` | Graphiti's default | OpenAI verbosity for the `GRALKOR_LLM_MODEL` client. OpenAI only. |
| `GRALKOR_LLM_THINKING_BUDGET` | Graphiti's default (no thinking config) | Gemini thinking budget for the `GRALKOR_LLM_MODEL` client: an integer of at least -1, where `0` turns thinking off and `-1` asks for a dynamic budget. Google only. |
| `GRALKOR_RERANKER_MODEL` | unset (the LLM's provider with Graphiti's default reranker model) | `"provider:model"` spec for the cross-encoder/reranker, built with its own provider's credential. |
| `GRALKOR_EMBEDDER_MODEL` | `google:gemini-embedding-2-preview` | Same form and same supported providers, for the embedder — chosen independently of the LLM, so `openai:` LLM + `google:` embedder is a valid pair (it needs both keys). |
| `GRALKOR_EMBEDDER_DIMENSION` | Graphiti's default | Positive integer embedding dimension (OpenAI truncates to it; Gemini requests it as `output_dimensionality`). Keep it consistent with existing graphs. |
| `GRALKOR_EMBEDDER_BATCH_SIZE` | `1` for a Google embedder | Positive integer: the most inputs a Google embedder sends per request (unset keeps one, avoiding the gemini-embedding-2-preview batching defect, getzep/graphiti#1467). Google only. |

A tuning setting configured for a provider that does not accept it — `GRALKOR_LLM_REASONING` or `GRALKOR_LLM_VERBOSITY` with a Google LLM, `GRALKOR_LLM_THINKING_BUDGET` with an OpenAI LLM, `GRALKOR_EMBEDDER_BATCH_SIZE` with an OpenAI embedder, or the same fields on a route — raises at startup naming the setting and the provider. A value that does not parse (a non-number temperature, an integer setting that is not a positive integer) raises naming the variable and the value.

### Plugin mount options

```elixir
{JidoGralkor.Plugin,
 %{
   agent_name: "Susu",
   runtime_config: %{destinations: [], lenses: [], reflections: []}
 }}
```

| Option | Required | Default | What it does |
| --- | --- | --- | --- |
| `:agent_name` | yes | — | Non-blank string naming the agent, planted on each query's tool context. Anything else raises at mount. |
| `:ingestion_lens` | no | unset (direct `memory_add`) | Packaged or `:runtime_config` Lens name receiving `memory_add`. An application-compatibility Lens is not available to a mounted agent unless it is also declared in that mount's runtime configuration. The removed `:default_lens` option raises and identifies this replacement. |
| `:runtime_config` | no | empty consumer collections | The complete consumer-owned Destination, Lens, and Reflection configuration for this agent. The packaged `personal` and `global` Destinations and `personal-chat` Lens are installed alongside it; there are no packaged Reflections. Invalid startup configuration prevents the plugin from mounting. |

The removed `:capture_destination` option raises `ArgumentError` with migration guidance: capture was removed in `18.0.0`; see [Remembering conversations](#remembering-conversations).

Per-turn, `tool_context[:lens]` overrides `:ingestion_lens` and must name a Lens; an explicit `nil` selects direct `memory_add`. Signals may reach the agent by cast or by `Jido.AgentServer.call`; synchronous calls require the agent to be registered under a Jido instance so the plugin can resolve its owning AgentServer. Selecting a Lens runs its process without an additional direct write. It does not change search selectors.

Search selection is invocation-local, not a plugin mount option. `memory_search` accepts optional `destinations` (it offers no writer selection; call `Gralkor.Client.search/2` with `writers` or `excluded_writers` for that); the removed `:search_destinations` mount option raises with migration guidance.

Replace the complete configuration for one running agent with `JidoGralkor.Runtime.replace(agent_server_pid, runtime_config)`. Runtime-targeted APIs accept the owning AgentServer PID. Validation and resolution complete before the three collections become active as one snapshot; an error leaves the old snapshot untouched. If the target has no available Gralkor runtime, the operation raises instead of falling back to application compatibility configuration. If that runtime fails, its linked AgentServer terminates and the consumer's supervisor must start a replacement agent with the current durable configuration.

### Dynamic runtime workflow

A running agent can receive new Destinations, Lenses, and Reflections without restarting. The following example assumes `agent_server` is the PID of an AgentServer with `JidoGralkor.Plugin` mounted. It installs a shared `release-evidence` Destination, a Lens, and a Reflection that writes its assessment to that Destination:

```elixir
runtime_config = %{
  destinations: [%{name: "release-evidence"}],
  lenses: [
    %{
      name: "release-notes",
      destination: "release-evidence",
      ontology: Gralkor.DefaultOntology,
      ingestion: Gralkor.Lens.Ingestion.Store
    }
  ],
  reflections: [
    %{
      name: "release-assessment",
      outputs: [%{kind: :destination, destination: "release-evidence"}],
      chain_of_thought: %{
        steps: [
          %{
            label: "assess",
            directions: "Assess the supplied release evidence and identify remaining risks.",
            output: %{"assessment" => "string", "risks" => "Array<string>"}
          }
        ]
      }
    }
  ]
}

:ok = JidoGralkor.Runtime.replace(agent_server, runtime_config)

{:ok, representations} =
  Gralkor.Client.ingest_with_representation(agent_server, %Gralkor.Ingest{
    id: "release-42-evidence",
    operator_id: "operator-42",
    lens: "release-notes",
    source_kind: :document,
    source_description: "release verification report",
    content: "The canary completed successfully and rollback was verified."
  })

consumer = self()
callback = fn result -> send(consumer, {:release_assessment, result}) end

{:ok, "release-42-assessment"} =
  Gralkor.Client.reflect(
    agent_server,
    "release-assessment",
    %{
      id: "release-42-assessment",
      operator_id: "operator-42",
      invocation_context: %{release: "42"},
      representations: representations
    },
    callback
  )
```

Ingestion returns completed representations; the consumer explicitly submits them to the Reflection. Reflection submission returns immediately, so the consumer can continue working. Its callback later sends `{:release_assessment, result}` to the consumer process. On success, `result` contains `outcome: :delivered`, the invocation ID, and the produced `%Gralkor.Artefact{}`; the artefact is then searchable in `release-evidence`. Keep the receiving process alive and handle the terminal outcomes described in [Configure Reflections](#configure-reflections).

Replacement supplies all three consumer collections, not a patch. Include every consumer definition that should remain available; packaged definitions stay installed. `JidoGralkor.Runtime.snapshot(agent_server)` returns the current consumer configuration for preparing another replacement. Already admitted work retains its resolved definitions and output Destination; later requests use the new snapshot. An invalid replacement returns `{:error, reason}` and leaves the previous configuration active.

The consumer owns persistence and scheduling. Save the configuration in the application's durable store and supply it again through the plugin's `runtime_config` when starting a replacement agent. Work interrupted by agent termination does not survive the restart; use stable invocation IDs when resubmitting it.

Validation rejects the complete candidate when it contains a blank or duplicate name, an unknown definition field, a name reserved by a packaged definition (`personal`, `global`, or `personal-chat`), a Destination under the reserved `personal/` or `operator/` namespaces, a retired `operator` or `default` name, a Lens or Reflection name containing a provenance delimiter, a reference to an unregistered Destination, a Lens retaining the removed `:write` field (the error says what to do instead), an invalid ingestion module, ontology, or Chain of Thought, or a custom entity kind named `Entity`, `Episodic`, or `Community`. Reads observe either the complete previous snapshot or the complete replacement, never a mixture. Changing or removing a definition never migrates or deletes stored memory: stored provenance keeps the Lens or Reflection name it was written under, delivered artefacts stay unchanged, and graphs remain in place.

## A complete configuration

Everything above, in one deployment. Three files.

**Ontologies are modules referenced by writers.** Define an ontology as ordinary compiled Elixir in your own `lib/`, then select it on each appending Lens or Reflection Destination output that should extract with it. Destinations only name graphs.

```elixir
# lib/my_app/ontologies.ex — compiled code. Named by writer definitions below.
defmodule MyApp.Ontology do
  use Gralkor.Ontology, entities: :strict, relationships: :scoped

  entity Teammate, "A person the agent works with." do
    field :handle,   :string, required: true, doc: "stable login handle"
    field :timezone, :string,                 doc: "IANA tz"
  end

  entity WorkingPreference, "A way a teammate prefers to work." do
    field :description, :string, required: true
  end

  from Teammate do
    prefers WorkingPreference do
      field :since, :string, doc: "date first observed"
    end
  end
end
```

```elixir
# config/runtime.exs
import Config

config :jido_gralkor,
  # Backend — pick one. Remote wins if both are present.
  falkordb: [
    host: System.fetch_env!("FALKORDB_HOST"),
    port: String.to_integer(System.fetch_env!("FALKORDB_PORT")),
    username: System.get_env("FALKORDB_USERNAME"),
    password: System.get_env("FALKORDB_PASSWORD"),
    ssl: System.get_env("FALKORDB_SSL") == "true"
  ],

  # Tuning — optional, shown at its default.
  recall_deadline_ms: 12_000

```

```elixir
# lib/my_app/chat_agent.ex — the mount owns this agent's complete domain configuration.
plugins: [
  {JidoGralkor.Plugin,
   %{
     agent_name: "Susu",
     ingestion_lens: "observations",
     runtime_config: %{
       destinations: [],
       lenses: [
         %{
           name: "observations",
           destination: "global",
           ontology: MyApp.Ontology,
           ingestion: Gralkor.Lens.Ingestion.Store
         },
         %{
           name: "decisions",
           destination: "global",
           ontology: MyApp.Ontology,
           ingestion: MyApp.DecisionIngestion
         }
       ],
       reflections: [
         %{
           name: "release-review",
           outputs: [
             %{kind: :destination, destination: "global"}
           ],
           chain_of_thought: %{
             steps: [
               %{
                 label: "review",
                 directions: "Review the supplied release evidence.",
                 output: %{"assessment" => "string", "approved" => "boolean"}
               }
             ]
           }
         }
       ]
     }
   }}
]
```

That mount writes `memory_add` calls through the `"observations"` Lens to `global`. Memory search independently defaults to every accessible Destination registered for this agent and may narrow each call by Destination and Lens. Ingestion does not invoke Reflections; a consumer or consumer-owned scheduled job submits a named Reflection asynchronously when its workflow requires synthesis.

**Ontology placement.** Lenses and Reflection Destination outputs default to Jido Gralkor's open `Gralkor.DefaultOntology`. Applications attach custom ontology modules to their writers. If an older deployment set `config :jido_gralkor, :ontology`, remove it and select the module on each Lens or Reflection Destination output that needs it.

## Wire it on your agent

```elixir
defmodule MyApp.ChatAgent do
  use Jido.Agent,
    name: "my_chat",
    strategy:
      {Jido.AI.Reasoning.ReAct.Strategy,
       tools: [
         JidoGralkor.Actions.MemorySearch,
         JidoGralkor.Actions.MemoryAdd,
         # ... your other tools
       ],
       system_prompt: """
       You are a helpful assistant with long-term memory.

       Use memory_search when answering benefits from past context.
       Use memory_add to record explicit insights you want to preserve.
       """,
       request_transformer: MyApp.ChatAgent.RequestTransformer},
    default_plugins: %{__memory__: false},
    plugins: [
      {JidoGralkor.Plugin,
       %{
         agent_name: "Susu",
         ingestion_lens: "observations",
         runtime_config: %{
           destinations: [],
           lenses: [
             %{
               name: "observations",
               destination: "global",
               ontology: MyApp.Ontology,
               ingestion: Gralkor.Lens.Ingestion.Store
             }
           ],
           reflections: []
         }
       }}
    ]

  # Optional: pin tool_choice to memory_search on iteration 1 so the agent
  # itself authors a focused recall query in-thread.
  defmodule RequestTransformer do
    @behaviour Jido.AI.Reasoning.ReAct.RequestTransformer

    @impl true
    def transform_request(_request, state, _config, _runtime_context) do
      {:ok, JidoGralkor.ReAct.maybe_force_memory_search(%{}, state)}
    end
  end
end
```

The plugin claims Jido's `:__memory__` slot. On `ai.react.query`, it plants `:session_id` (when a thread is committed), `:agent_name`, and the selected ingestion `:lens` on the signal's `tool_context`. The optional Destination selector comes from each `memory_search` call. Recall itself is the LLM's job — `JidoGralkor.ReAct.maybe_force_memory_search/2` is the cheapest way to force it on iteration 1. The plugin captures nothing on completion or failure; remember conversations yourself as described in [Remembering conversations](#remembering-conversations).

Set `tool_context[:lens]` on an individual query to override `ingestion_lens` for that turn's `memory_add` calls.

## What happens at runtime

**Session identity.** `session_id` is the current Jido thread id (read from `agent.state[:__thread__].id`, populated by `Jido.Thread.Plugin`). The plugin does not mint its own identifier — Jido's thread lifecycle is the single source of truth.

**Destinations.** Every Lens and every Reflection Destination output references a registered Destination, which resolves to one logical graph ID: `global`, `personal/<operator id>`, or an application Destination's exact shared name. The packaged names `personal` and `global`, and application names beginning `personal/` or `operator/`, are reserved and rejected. The retired `operator` Destination raises migration guidance and can never resolve as a shared graph. At the Graphiti boundary, each logical ID is encoded exactly once as `g_` followed by the lowercase hexadecimal encoding of every original byte. Lenses and Destination outputs govern their own extraction. Multiple writers may save to the same Destination.

The physical encoding replaces the former lossy `-` and `/` to `_` normalisation. Graphs stored under old physical names are not read or migrated automatically; migrate them only from known logical Destination/operator IDs, or re-ingest their source content, because underscores cannot recover the original ID.

**Reflection invocation.** Ingestion completes its selected Lens process and invokes no Reflection. The consuming application owns the event, job, or schedule that selects a configured Reflection and submits it with `Gralkor.Client.reflect/5`. Submission returns its replay-stable invocation ID immediately; the agent-owned runtime independently produces and delivers the artefact and reports the terminal outcome through the invocation callback.

**First-turn bootstrap.** On the very first query of a fresh agent, the thread isn't yet committed (the ReAct strategy's `ThreadAgent.append` runs after the plugin hook). The plugin plants `:agent_name` plus the selected ingestion `:lens` (nil for direct `memory_add`), but no `:session_id`. `memory_search` still searches for the current operator because public Search does not depend on conversation-session identity.

**Error contracts.** Invalid configuration, invalid Lens requests, non-PID runtime targets, and unavailable targeted runtimes raise. Runtime-targeted operations never redirect to application compatibility configuration. Valid runtime-targeted `Gralkor.Client.ingest/2`, `replace/2`, `search/2`, `reflect/5`, and adapter operations return tagged success/error tuples; the ReAct search action propagates those errors. The asynchronous `memory_add` action logs background failures and still returns immediately, as described below.

**Memory search results.** `Gralkor.Client.search/1,2` returns structured records for consumers that control their own presentation: one `%{destination:, facts:, nodes:, episodes:}` map per Destination. The `memory_search` action runs that one search and returns readable sections in `{:ok, %{sections: [%{heading:, text:}]}}`: every memory is one bullet in the section of whoever wrote it (`Lens:` sections first, then `Reflection:`, then a direct or unknown `Source:`), followed by an `Entities in <Destination> memory` section for each Destination that returned entities. A bullet's first line is the memory's main text, and every other field the memory carries (a Reflection payload's fields, such as a generalisation's `level` and `evolves_from`, or an entity's attributes) follows on its own indented `key: value` line, with lists of objects as nested bullets. The first line of each fact and episode ends with when it was true and its source, as in `(valid from 2026-10-02 00:00 UTC to 2026-10-12 00:00 UTC; source: incident review)`: each date is the day and the time in UTC to the minute. A memory is cut only past 4,000 characters, counting all of its lines, and says so. The explicit `JidoGralkor.MemorySearchPresentation.sections/1` formatter gives each section its own character limit (Lens 12,000, Reflection 8,000, Source 6,000, Entities 6,000), with no limit across sections; a section over its limit omits whole memories and ends with its own omission count. `text/1` joins sections into one text. It works with unmodified Jido AI 2.3.0. See [the schema, format, and consumer migration](DESTINATIONS.md#readable-memory-search).

For example, the consuming agent receives these sections (each heading over its own text):

```text
Lens: jira
- Payment retries must use an idempotency key. (valid from 2026-10-30 00:00 UTC; source: PAY-142)
- Settlement retried failed requests twice. (valid from 2026-10-02 00:00 UTC to 2026-10-12 00:00 UTC; source: incident review)
- PAY-142: settlement retries double-charged a customer when the worker restarted. (valid from 2026-10-30 00:00 UTC; source: PAY-142)

Reflection: generalisations
- Begin Payments migrations with a reversible, limited-scope trial. (valid from 2026-10-29 00:00 UTC)

Entities in global memory
- settlement worker: Retries failed requests three times.
```

When a section omits memories to fit its limit, its text ends with a notice such as `3 more memories omitted (section limit).` Treat each section's `text` as readable text; do not JSON-decode it. For programmatic access, call `Gralkor.Client.search/1,2` and read each Destination's `facts`, `nodes`, and `episodes` directly.

**`memory_add` is async.** The tool returns `"Ingesting."` immediately and does the storage call in a background `Task`. Graphiti's entity/edge extraction can take tens of seconds; you don't want the agent waiting. Failures are logged; best-effort storage is the contract.

## Configure Lenses

A Lens is a named memory ingestion process that targets a Destination; the package supplies `personal-chat`, and applications may declare additional Lenses. A Lens selects its extraction ontology and sends content through an ingestion process.

A Lens declares its Destination and the ingestion process Gralkor invokes when content is sent through it.

The ontology is a module you compile into your own application — declared once in `lib/`, then named by each appending Lens that should extract with it:

```elixir
# lib/my_app/ontology.ex
defmodule MyApp.Ontology do
  use Gralkor.Ontology, entities: :strict, relationships: :scoped

  entity Teammate, "A person the agent works with." do
    field :handle,   :string, required: true, doc: "stable login handle"
    field :timezone, :string,                  doc: "IANA tz"
  end

  entity WorkingPreference, "A way a teammate prefers to work." do
    field :description, :string, required: true
  end

  from Teammate do
    prefers WorkingPreference do
      field :since, :string, doc: "date first observed"
    end

    trusts Teammate
  end
end
```

Point as many Lenses as your application needs at `global`, `personal`, or an application Destination. Several Lenses may use the same Destination with different ontologies:

```elixir
runtime_config = %{
  destinations: [],
  lenses: [
    %{
      name: "observations",
      destination: "global",
      ontology: MyApp.Ontology,
      ingestion: Gralkor.Lens.Ingestion.Store
    },
    %{
      name: "decisions",
      destination: "global",
      ontology: MyApp.Ontology,
      ingestion: MyApp.DecisionIngestion
    }
  ],
  reflections: []
}
```

Destination names control visibility: `personal` resolves a separate `personal/<operator id>` graph for each operator; `global` and application Destination names resolve to one shared graph each.

`Gralkor.Lens.Ingestion.Store` is the built-in straight-through process. A consumer can define any other ingestion process by implementing one callback:

```elixir
defmodule MyApp.DecisionIngestion do
  @behaviour Gralkor.Lens.Ingestion

  @impl true
  def ingest(request, store) do
    with {:ok, decisions} <- MyApp.Decisions.extract(request.content) do
      Enum.reduce_while(decisions, :ok, fn decision, :ok ->
        case Gralkor.Lens.Store.add(store, decision, request.source_description) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end
end
```

The callback receives the original `%Gralkor.Ingest{}` request and a Lens-bound `%Gralkor.Lens.Store{}`. It decides whether to make zero, one, or many writes and can use `Gralkor.Lens.Store.add/3` and `search/3`. The selected Destination supplies the graph; the Lens supplies the ontology.

The plugin mount chooses how an agent uses the registered Lenses:

```elixir
{JidoGralkor.Plugin,
 %{
   agent_name: "Susu",
   ingestion_lens: "observations",
   runtime_config: runtime_config
 }}
```

- `ingestion_lens` receives `memory_add` calls unless a turn supplies `tool_context[:lens]`.

Search is independent of that mount. With only a query, `memory_search` searches every accessible registered Destination; an optional `destinations` list narrows one invocation:

```elixir
%{query: "What did earlier rollouts teach us?", destinations: ["global", "release-notes"]}
```

Consumers pass the owning AgentServer PID whose runtime configuration should resolve each named operation. A search resolves all selected Destinations from one atomic snapshot:

```elixir
:ok =
  Gralkor.Client.ingest(agent_server, %Gralkor.Ingest{
    id: "release-planning-2026-08-28",
    operator_id: "operator-42",
    lens: "decisions",
    source_kind: :conversation,
    content: "We chose Friday.",
    source_description: "release planning"
  })

{:ok, memories} =
  Gralkor.Client.search(agent_server, %Gralkor.Search{
    operator_id: "operator-42",
    query: "When should we release?",
    destinations: ["global"]
  })

```

Every ingestion requires a non-blank `operator_id`, a non-blank replay-stable `id`, and deterministic provenance through `source_kind`. Both identifiers are validated before Lens storage begins. A consumer may use that ingestion ID as a related Reflection invocation ID; `Gralkor.Reflection.Runner` derives the artefact ID from the operator ID, invocation ID, and Reflection name. Reusing an ingestion ID does not deduplicate the Lens episode write.

The supported source kinds are:

- `:conversation` accepts speaker-attributed text and becomes a Graphiti message episode.
- `:document` accepts text and becomes a Graphiti text episode.
- `:structured_record` accepts a JSON-compatible map or list, which Gralkor JSON-encodes for a Graphiti JSON episode.

`source_kind` says where the information came from; it is not a credibility, truth, opinion, or speculation rating. Gralkor validates the kind and its content shape before invoking a Lens or Graphiti. Callers using `Gralkor.Ingest` or `memory_add/4` declare the kind themselves (a chat transcript is `:conversation`), while legacy `memory_add/3` remains a document-text compatibility call. The same Graphiti extraction call receives static guidance to retain attribution and epistemic wording such as uncertainty or speculation—Gralkor does not run a second presentation-classification inference. Fact results resolve their originating episodes, which identify the writer shown on recall.

Lens episodes record writer provenance by suffixing their source description with ` [lens: <Lens name>]`; Reflection episodes use the exact source description `reflection:<Reflection name>`. Both registries reject names containing the Lens delimiter so these forms stay unambiguous. Direct writes persist `Episodic._gralkor_writer = "direct"`; search trusts that stored field and returns the original source description with `writer: :direct`. Historical text ending in ` [gralkor: direct]` without that field is returned unchanged and without `writer: :direct`, but writer filters count it as written by `direct`.

Search takes `%Gralkor.Search{operator_id, query, destinations, writers, excluded_writers, entity_types, edge_types, ingested_at, dated_at}` and returns everything relevant (`ingested_at`, a `DateTime`, keeps only episodes, facts, and entities ingested (created) at or after it; `dated_at`, a `DateTime`, keeps only memory whose content is dated at or after it, whenever it was ingested: an episode by its reference time, a fact by the time it became true, else its episode's reference time, else its creation time, and an entity by its creation time; both may be given, and every result must pass both. On Graphiti the exact fact query reads facts through the `RELATES_TO` range indexes (with both times, only one through the index and the other checked on each fact read: `dated_at` when it is the later time and all three of its fields are indexed, otherwise `ingested_at`), the exact entity query through `Entity.created_at`, and the full-text queries and vector lookups check the times on each hit or candidate, so their cost follows the hits or the 2,000 candidates, not the window; times compare as graphiti's `+00:00` UTC text; measured numbers are in CHANGELOG 19.8.0): by default every accessible registered Destination (the current operator's private `personal/<operator id>` logical graph plus every shared Destination), or the supplied `destinations`. Each Destination is searched once, concurrently, by one Graphiti `search_` call that ranks edges, nodes, and episodes together, and the result is one `%{destination:, facts:, nodes:, episodes:}` map per Destination in selected order. Each kind keeps relevance order and every Destination returns at most fifty facts, twenty nodes, and fifteen episodes (`Gralkor.Search.limits/0`). Every fact carries its edge's `relationship` name and its `source_node` and `target_node` as `%{uuid:, name:}` (`nil` in the in-memory test backend, whose facts are stored episode text and which extracts no entities, so its `nodes` are always empty) along with its sources. Episodes identify their actual source: direct and historical unmarked episodes remain available without invented Lens or Reflection authorship, historical `operator` Lens markers remain unchanged, and Reflection episodes carry their whole artefact as `artefact: %{id:, payload:}` once extraction has durably completed. Supplied `entity_types` restrict nodes and also require both endpoint entities of each fact to carry a selected type; supplied `edge_types` restrict facts only; neither restricts episodes. If one Destination's search fails, the whole search returns that error rather than partial results; a Destination search that exits instead of returning becomes `{:error, {:destination_search_exited, destination_name, reason}}` and does not crash the caller.

`writers` and `excluded_writers` filter by who produced the memory, without adding or narrowing Destinations. A writer is `lens:<registered Lens>`, `reflection:<Reflection name>` (memory a Reflection's Destination output stored), `direct` (`memory_add` and conversations captured before 18.0.0), `unknown` (memory whose writer could not be determined), `lens:*` (every Lens), or `reflection:*` (every Reflection). Included `writers` keep only episodes an included writer wrote, facts drawn from such an episode (their `sources` keep only included writers' episodes), and entities such an episode mentions. `excluded_writers` leave out episodes an excluded writer wrote and facts and entities produced only by excluded writers, so a fact or entity another writer also produced stays and cross-source relationships survive; kept facts' `sources` never name an excluded writer. Supplied together, a result is returned only when an included writer produced it and a writer that is not excluded produced it. Type filters restrict the remainder further, and a writer named more than once is applied once. Any other writer raises `ArgumentError`, saying whether it was included or excluded and naming the value, before any Destination is searched.

Every `Episodic`, `RELATES_TO` edge, and `Entity` records its writers in `_gralkor_writers` (an episode its one writer, a fact the writers of every episode it was drawn from, an entity the writers of every episode that mentions it), updated after every episode write so a later writer is added, never substituted. On FalkorDB the writer filters are per-record checks of those writers inside graphiti's node, edge, and episode full-text queries, before ranking and the per-Destination limits, so other writers cannot crowd a writer's results out and a filtered search takes about as long as an unfiltered one (graphiti-core 0.31.2 has no such filter, so `GraphitiPool` wraps its filter constructors and episode full-text search once at pool start, after checking each wrapped function's pinned signature; startup raises naming the function and the pinned graphiti-core version if one changed). Memory written before writers were recorded is given them, from its episodes' provenance, the first time its graph instance is built after upgrading, and the pool logs what it recorded.

```elixir
{:ok, [%{destination: "global", facts: facts, nodes: nodes, episodes: episodes}]} =
  Gralkor.Client.search(agent_server, %Gralkor.Search{
    operator_id: "operator-1",
    query: "what changed in the parser",
    destinations: ["global"],
    writers: ["lens:git"]
  })

# Everything in every accessible Destination except what the "git" Lens alone wrote.
{:ok, results} =
  Gralkor.Client.search(agent_server, %Gralkor.Search{
    operator_id: "operator-1",
    query: "what did we decide about the parser",
    excluded_writers: ["lens:git"]
  })
```

`result_type`, `artefact_id`, and `max_results` were removed in 12.0.0, and `lenses`, `excluded_lenses`, and `limits` in 17.0.0; setting one raises `ArgumentError` with migration guidance. See [DESTINATIONS.md](DESTINATIONS.md#search).

Runtime and plugin configuration fail fast for blank, duplicate, reserved, retired, or malformed Lens definitions and for unknown Lens names. The retired `"default"` and `"operator"` Lens names raise with guidance to select `"personal-chat"` or direct `memory_add`. No Lens is selected implicitly. The packaged Lens accepts every existing supported source kind through its Store process.

### Ontology DSL

Each writer ontology is a module declared with `Gralkor.Ontology`:

- `entity Foo do field … end` declares an entity. `field :name, :type, opts` supports `:string | :integer | :float | :boolean`, plus `required: true` and `doc:` (rendered as the Pydantic field description).
- An optional `:string` field may add `max_length: n` (a positive integer). graphiti drops an optional string attribute longer than 250 characters unless the field states its own limit, so a field that holds several sentences — `field :approach, :string, doc: "…", max_length: 1000` — declares one. A value longer than the declared length is still dropped (not truncated) and the field keeps its earlier value. The schema the model fills carries no length limit. `max_length` on a required or non-string field, or a non-positive or non-integer value, fails compilation. It works the same on an edge property in a relationship's `do` block, and every `from` block that repeats a verb must give that property the same `max_length`.
- `entity Foo, "when to extract one" do … end` adds a description, rendered as the extracted type's own description. Graphiti's extractor reads it to decide when to mint the entity, so a type whose name alone is ambiguous — `Preference`, `Pattern`, `Learning` — is extracted far more reliably with one. The description must be a literal string.
- `from Source do verb Target [do field … end] end` declares outgoing relationships from `Source`. The verb's name becomes the edge type in graphiti (`prefers` → `"PREFERS"`, `relates_to` → `"RELATES_TO"`). The optional `do` block carries edge properties.
- Same verb in multiple `from` blocks becomes one edge type with multiple endpoint pairs.
- `entities: :strict` excludes graphiti's generic `Entity` extraction — only your declared types survive. `entities: :open` lets graphiti extract generic Entity nodes alongside yours.
- `relationships: :scoped` populates graphiti's `edge_type_map` from your declared `(src, dst)` pairs, so named edges only fire between declared endpoints. `relationships: :open` drops the map; graphiti's default applies. Either way, graphiti always extracts edge candidates — generic fall-through edges between unconstrained pairs are not closed off.
- Both opts are required at `use` — no defaults; pick deliberately.

**Protected names.** Runtime configuration and the application-compatibility Lens registry reject custom entity kinds named `Entity`, `Episodic`, or `Community`, which are Graphiti core labels; `Person` is not reserved. Graphiti also rejects a custom entity attribute whose field name collides with its own `EntityNode`: `uuid`, `name`, `group_id`, `labels`, `created_at`, `summary`, `attributes`, and `name_embedding`. The DSL does not currently catch field collisions at compile time, so `field :name, :string` compiles and then raises `EntityTypeValidationError` from Python on the first write through the Lens that selected the ontology. Name fields for what they hold — `handle`, `title`, `statement` — rather than reaching for `name` or `summary`.

On each store write, graphiti receives the selected Lens or Reflection ontology's `entity_types`, `edge_types`, `edge_type_map`, and `excluded_entity_types`, translated from the module's compile-time payload.

## Configure Reflections

A Reflection is a named synthesis process declared in one agent's runtime configuration with an inline structured Chain of Thought and exactly one Destination output. The consumer decides when it runs; after admission, that agent's JidoGralkor runtime owns production, Destination delivery, retry, abandonment, and the invocation callback.

The Reflection Runner advances the ordered CoT steps and validates each step's exact output contract. Each step uses Jido AI's standalone ReAct runtime for model and tool turns, preserving the supplied tools and invocation context. Prompts are sent without the standalone `CallWithTools` action's 100,000-character cap; the configured model's context limit still applies. Each model call may produce up to 32,768 output tokens, which on a reasoning model include its reasoning. When a model call's connection is closed, times out, or is refused before any HTTP status arrives, and ReqLLM's own three immediate retries fail too, the Runner makes that call again after 1 second, then 2, then 4, continuing the step from its last finished model or tool call. A provider failure, invalid structured output, or exhaustion of the step's iteration limit fails the Reflection before any later step or partial artefact is returned.

`Gralkor.Reflection.Runner.run/3` and `run_step/3` take three limits, each a positive integer (anything else raises `ArgumentError` naming the option and the value before any inference): `:tool_timeout_ms`, the time allowed for one tool call (default 30,000; a tool call that runs longer fails and the model receives that failure within the step), `:max_iterations`, the model requests one step may make (default 10; a step that reaches it fails with `:max_iterations`), and `:tool_concurrency`, the tool calls of one model answer that run at once (default 1). `Runner.default_limits/0` returns the defaults. A model request or tool round that gets no answer within the tool timeout plus 60 seconds fails the step with `{:no_response_within, ms}`.

`Runner.run_step/3` runs one step on its own, with no Reflection, artefact, or final-step rule. It fills the directions' placeholders once from the values given, runs the step with the tools, tool context, optional model and reasoning effort, observer, and limits given, and returns the step's outputs checked against their declared types, or the step's failure as the bare reason:

```elixir
{:ok, %{"summary" => summary}} =
  Gralkor.Reflection.Runner.run_step(
    %{
      directions: "Summarise {{ ticket }}.",
      output: %{"summary" => "string"},
      model: %{provider: :openai, id: "gpt-5"},
      reasoning_effort: :low
    },
    %{"ticket" => "OPS-12"},
    tools: host_tools,
    tool_context: host_tool_context,
    observer: fn telling -> send(watcher, telling) end,
    tool_timeout_ms: 30_000
  )
```

An `:observer` function given to either entry point is told, during built-in inference, `{:model_request_started, %{id:, model:}}` and then `{:model_request_finished, %{id:, duration_ms:, usage:}}` or `{:model_request_failed, %{id:, duration_ms:}}` (the request failed, or got no answer in the time allowed) for each model request, and `{:tool_started, %{id:, name:, arguments:}}` and `{:tool_completed, %{id:, name:, duration_ms:, ok?:, result:}}` for each tool call, where `result` is the text the model receives. `run/3` also tells it `{:step_started, label}`, `{:step_finished, label}`, or `{:step_failed, label}`; `run_step/3` tells no step events.

The package supplies no Reflections: every Reflection a runtime runs is declared in that agent's `runtime_config.reflections` (the packaged `generalisations` and `erl` Reflections were removed in 19.0.0). A Destination output's optional `:ontology` defaults to `Gralkor.DefaultOntology`.

```elixir
runtime_config = %{
  destinations: [],
  lenses: [],
  reflections: [
    %{
      name: "release-review",
      outputs: [
        %{
          kind: :destination,
          destination: "global",
          ontology: MyApp.ReleaseOntology
        }
      ],
      chain_of_thought: %{
        steps: [
          %{
            label: "review",
            directions: "Review the supplied release evidence.",
            output: %{"assessment" => "string", "approved" => "boolean"}
          }
        ]
      }
    }
  ]
}
```

A consumer submits a configured Reflection through the AgentServer that owns it. Submission returns the replay-stable invocation ID without waiting for inference, storage, or callback delivery:

```elixir
operator_id = "operator-42"
invocation_id = "release-2026-09-02"

invocation = %{
  id: invocation_id,
  operator_id: operator_id,
  invocation_context: %{reason: "release decision"},
  representations: completed_representations
}

review_consumer = self()
callback = fn result -> send(review_consumer, {:release_review, result}) end

{:ok, ^invocation_id} =
  Gralkor.Client.reflect(
    agent_server,
    "release-review",
    invocation,
    callback,
    tools: host_tools,
    tool_context: host_tool_context
  )
```

`reflect/5` accepts only `:tools`, `:tool_context`, `:inference`, and `:tool_executor` options; any other option returns `{:error, {:unsupported_reflection_options, keys}}` before production starts, so callers cannot override artefact identity or the retry window.

The invocation may carry `reference_time`, the `DateTime` (a date and time with a time zone) its artefact tells of, such as the end of the period a review covers. Delivery stores the artefact with that reference time on every attempt, as `Gralkor.Destination.Storage.put_artefact/5` does below, so the artefact's episode is dated by it and search by `dated_at` finds it by that time. Without it (or with `nil`), the episode is dated by the time of the delivery, as before 19.8.0. Any other value raises `ArgumentError` naming `reference_time` before the Reflection is admitted. When the configured `:destination_storage` cannot store a reference time (it implements only `put_artefact/4`), an invocation carrying one is refused at admission with `{:error, {:reference_time_unsupported, module}}` and no production starts, so no inference is spent on an artefact that could not be stored; `Gralkor.Destination.Storage.reference_time_support/1` answers the same question. The time does not reach the Chain of Thought.

The callback eventually receives a map with `:invocation_id`, the terminal `:outcome`, and `:artefact` when production succeeded. A successful delivery reports `outcome: :delivered`. A production failure outside the HTTP 4xx/5xx classifications reports `{:production_failed, reason}`. An HTTP 4xx production failure or exhausted HTTP 5xx retries reports `{:abandoned, %{stage: :production, reason: reason}}`. Delivery abandonment reports `{:abandoned, %{stage: :delivery, reason: reason}}` and still includes the produced artefact.

Each admitted invocation progresses independently. A 5xx failure from inference or Destination delivery retries with exponential backoff until success or twenty-four hours from that stage's first failed attempt. A 4xx failure, or a delivery failure carrying no HTTP status, is abandoned immediately. Unfinished work terminates with the agent, whether it stops normally or crashes, without invoking its callback; the consumer owns durable scheduling and may resubmit after its supervisor starts a replacement agent.

Each inline Chain of Thought contains an ordered, non-empty `steps` list. A step declares a non-blank `label`, natural-language `directions`, and an exact non-empty structured `output` schema. Output types are `string`, `boolean`, `integer`, recursively typed arrays such as `Array<string>`, and exact objects such as `{ content: string; level: integer }`. Later directions may interpolate only prior outputs with `{{output_name}}`: everything between the double braces, with surrounding spaces removed, is the output's name, so `{{ blocked tasks }}` fills in an output named `blocked tasks`, and a placeholder naming no earlier output is refused whatever characters other than braces it holds. A placeholder holds no brace, so `{{` with another brace before its closing `}}` is plain text, never a placeholder, and an output name holding `{` or `}` is refused. Text a consumer adds to the parsed directions after validation is not checked: when the Runner fills in a step, double braces that name no earlier output reach the model as written, and a filled-in value is never filled in again. Each step receives the invocation identity and context, completed lensed representations, host tools, and tool context; the Runner searches no memory of its own, so a Reflection that needs stored memory reads it through its tools. The final step becomes one `%Gralkor.Artefact{}` whose fields are exactly `id` and `payload`.

Programmatic requests and consumer-owned scheduled jobs use the same `Client.reflect/5` path. Gralkor does not own cron, calendar scheduling, or durable job state.

Multiple Reflections and Lenses may save to the same Destination. Search selects Destinations directly, and Reflection artefacts arrive whole among each Destination's episodes:

```elixir
{:ok, [%{destination: "personal", episodes: episodes}]} =
  Gralkor.Client.search(agent_server, %Gralkor.Search{
    operator_id: "operator-42",
    query: "What release approaches have worked?",
    destinations: ["personal"]
  })

artefacts = for %{artefact: artefact} <- episodes, do: artefact
```

An application that produces an artefact itself stores it through the same Destination output with `Gralkor.Destination.Storage.put_artefact/5`:

```elixir
:ok =
  Gralkor.Destination.Storage.put_artefact(
    output,
    "release-review",
    "operator-42",
    artefact,
    reference_time: ~U[2026-09-02 17:00:00Z]
  )
```

Options are `:storage` (a storage module, default the configured `:destination_storage`) and `:reference_time`, an optional `DateTime` the artefact's content tells of. On Graphiti it is converted to UTC and given to graphiti as the episode's reference time, exactly as `Gralkor.Ingest`'s `reference_time` is: the episode's `valid_at`, the `reference_time` of the facts drawn from it, and the time relative dates in the content are resolved against. Without it (or with `nil`), the storage is called through `put_artefact/4` exactly as before 19.8.0 and the episode is dated by the time of the write. Any other value raises `ArgumentError` naming `reference_time` before anything is written. A storage module receives a reference time through the optional callback `put_artefact/5` (`opts` holds only `reference_time:`); a module that implements only `put_artefact/4` keeps working for puts without a reference time, and a put with one returns `{:error, {:reference_time_unsupported, module}}` without calling it (`Gralkor.Destination.Storage.reference_time_support/1` returns `:ok` or that error without putting anything). The in-memory Destination storage records the time on the stored artefact, so its `dated_at` compares it, while `ingested_at` still compares the time the artefact was stored.

The first stored write of an artefact fixes its reference time. Writing the same artefact again with another reference time, or none, is not a conflict and changes nothing: a write whose extraction completed is confirmed without extraction, and a write that resumes an episode stored without durable extraction completion keeps the stored episode's `valid_at` on the episode and its facts (a repeat that supplies a reference time also gives graphiti that `valid_at` as the end of its window of previous episodes; one that supplies none keeps the window 19.7.0 used, ending at the time of the repeat). A write that failed before its claim-fenced transaction committed stored nothing, so the next write is the first stored write and its reference time (or the time of that write) is used.

The deterministic UUID derives from the operator ID, invocation ID, and Reflection name, but the artefact itself contains no producer identity. Before extraction, Graphiti waits for a graph uniqueness constraint and acquires a graph-backed UUID claim with a renewable lease, so independent application runtimes serialize equal work and reject conflicting immutable content before Graphiti's upsert can overwrite it. Lease expiry and renewal use the graph server's clock; every ownership transfer advances a generation. For a claimed deterministic UUID, the episode, every extracted entity and edge, and its extraction-completion marker persist in one generation-fenced FalkorDB query, so loss of ownership aborts the complete graph-effect set before it commits. Until that marker exists, canonical lookup retains the episode only as resumable storage state and search excludes it. Repeating an equal marked write is a successful confirmation without extraction; an equal unmarked deterministic episode re-enters normal extraction without rerunning the Runner.

Reflection artefact episodes written before the extraction-completion marker existed remain hidden because an absent marker cannot distinguish a fully extracted legacy write from a partial write. Invoke the original Reflection again with the same stable invocation ID and deliver its artefact to the same Destination to establish the marker; unmarked legacy episodes remain non-searchable. An operator-authored migration may mark a legacy episode only after independently verifying that its extraction completed and its immutable artefact content is the intended canonical value. This does not migrate an episode left under the former physical graph-ID encoding.

## Testing against the in-memory twin

`Gralkor.Client.InMemory` is a real implementation of `Gralkor.Client` (not a mock) that stores canned responses and records every call. Your agent's integration tests can hit it without any network:

For Lens-aware ingest calls, pair it with `Gralkor.Lens.Storage.InMemory` as shown in Required configuration. Destination search uses `Gralkor.Destination.Storage.InMemory` instead.

```elixir
setup do
  Gralkor.Client.InMemory.reset()
  :ok
end

test "agent recalls stored context" do
  Gralkor.Client.InMemory.set_recall({:ok, "<gralkor-memory>known fact</gralkor-memory>"})
  # ... exercise your agent, assert on responses, inspect recorded calls
end
```

The shared `Gralkor.ClientContract` macro suite exercises the in-memory twin. The production `Gralkor.Client.Native` adapter proves the same public port separately in its adapter tests.

Maintainers can use the project test aliases according to the feedback speed and runtime boundary they need:

```bash
mix test              # Unit and Integration; excludes Functional and Journey
mix test.unit         # Unit
mix test.integration  # Integration
mix test.functional   # Functional; may call real model providers
mix test.journey      # Journey
mix test.fast         # stale/affected Unit and Integration
mix test.changed      # stale/affected Unit, Integration, and Functional; excludes Journey
mix test.all          # Unit, Integration, Functional, Journey, and Node tests
```

Functional tests require their documented provider credentials and can send test inputs to external model providers. `mix test.fast` is the routine local feedback command; use `mix test.changed` only when the affected Functional boundary is intentionally available.

Run native test VMs sequentially in an isolated environment, such as a dedicated container or host. The first embedded runtime startup in a VM sweeps pre-existing bundled Redis server processes; sharing its process namespace with another embedded Gralkor runtime can terminate that runtime's server. Tests that temporarily reset the once-per-VM sweep guard restore its prior state afterward.

## What's in the library

The Jido glue:

- `JidoGralkor.Plugin` — `use Jido.Plugin, state_key: :__memory__, singleton: true`. Handles `ai.react.query` (planting session, agent, and selected ingestion Lens).
- `JidoGralkor.ReAct` — `maybe_force_memory_search/2` helper. Folds `tool_choice: %{type: "function", function: %{name: "memory_search"}}` into ReAct overrides on iteration 1; passes through unchanged on iterations 2+.
- `JidoGralkor.Actions.MemorySearch` — the ReAct tool that calls runtime-targeted `Gralkor.Client.search/2` for the current operator (or untargeted `search/1` when the tool context carries no runtime) for the current operator, using the optional Destination selector from that invocation, and renders every memory as one bullet under its writer, with every other field it carries on indented lines and entities last. It works before a thread is committed and short-circuits only a blank query.
- `JidoGralkor.Actions.MemoryAdd` — fire-and-forget ReAct tool.
- `JidoGralkor.Actions.MemoryBuildIndices` — admin tool. Description tells the LLM `DO NOT CALL` unless the user asked. Whole-graph index rebuild.
- `JidoGralkor.Actions.MemoryBuildCommunities` — admin tool. Same `DO NOT CALL` guard. Runs Graphiti community detection on this agent's `personal/<operator id>` graph.

The embedded Gralkor adapter (under `lib/gralkor/`):

- `Gralkor.Client` — adapter behaviour plus runtime-targeted `ingest/2`, `search/2`, and asynchronous `reflect/5` boundaries. Application-registry ingestion and search arities remain compatibility surfaces.
- `Gralkor.Client.Native` — production adapter; wires `Recall` and `GraphitiPool`.
- `Gralkor.Client.InMemory` — test twin.
- `Gralkor.Destination` and `Gralkor.Destination.Registry` — first-class named graphs shared by Lenses and Reflections. The full agreed model is in [DESTINATIONS.md](DESTINATIONS.md).
- `Gralkor.Lens`, `Gralkor.Ingest`, `Gralkor.IngestedRepresentation`, `Gralkor.Search` — resolved ingestion models, completed-ingestion representation, and consumer request values.
- `Gralkor.Lens.Store` / `Gralkor.Lens.Storage.Graphiti` — append and search capabilities for exact Destination graph identities.
- `Gralkor.Lens.Ingestion.Store` — the built-in straight-through ingestion process.
- `JidoGralkor.Runtime` — the per-AgentServer atomic configuration snapshot and supervisor for admitted Reflection production, Destination delivery, retry, and callback.
- `Gralkor.Reflection`, `Gralkor.Reflection.ChainOfThought`, and `Gralkor.Reflection.Runner` — structured declarations validated by the agent runtime and the inner ordered-inference engine.
- `Gralkor.Artefact` and `Gralkor.Destination.Storage` — producer-independent artefacts and their canonical Destination storage boundary.
- `Gralkor.Ontology` — compile-time DSL for declaring graphiti custom-entity ontologies (`entity`/`field`/`from`/verb macros).
- `Gralkor.Application`, `Gralkor.Python`, `Gralkor.GraphitiPool`, `Gralkor.Recall`, `Gralkor.Distill`, `Gralkor.Format`, `Gralkor.Config`, and `Gralkor.Message` — the embedded recall, transcript, and Graphiti pipelines.

The behavioural contract lives in [`test-trees/`](https://github.com/elimydlarz/jido_gralkor/tree/main/test-trees). Functional trees describe each application-visible feature, and the Journey tree describes the broad whole-application workflow. [`CLAUDE.md`](https://github.com/elimydlarz/jido_gralkor/blob/main/CLAUDE.md) carries the maintainer-facing mental model and project guidance.

## Publishing (maintainers)

`:jido_gralkor` is published to the public Hex registry as a package owned by the `elimydlarz` Hex user. Releases use that user's API key (`HEX_TOKEN`) loaded from the workspace `.env`; see the workspace `publish` skill for the full release flow.

```bash
$publish patch   # or minor | major | current
```

The skill loads `.env` and runs the full suite before changing release state, verifies or transfers the package to personal ownership, lets trunk-sync synchronize the version commit and default branch, publishes through the personal Hex token, and creates the lightweight `jido-gralkor-v<version>` tag through GitHub's API. Final verification requires that immutable tag to resolve to the published commit and the remote default branch to contain it, so later trunk-sync bookkeeping commits do not invalidate a completed release. Copy `.env.example` to `.env` and provide the configured inference credential, `HEX_TOKEN`, and a repository-scoped `GH_TOKEN` with Contents write permission.

## License

MIT.
