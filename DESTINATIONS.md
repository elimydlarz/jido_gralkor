# Destinations

A Destination is one logically named graph:

```elixir
%Gralkor.Destination{name: "global"}
```

Lenses and Reflection Destination outputs reference registered Destinations by name. Multiple writers may save information to the same graph.

## Graph identity

The package registers two Destinations:

- `global` is the single shared global graph. Its logical graph ID is exactly `global` for every operator.
- `personal` is private to one operator. Its logical graph ID is `personal/<same operator id>`.

An application cannot register a Destination named `personal` or `global`; configuration naming one is rejected rather than replacing the packaged Destination. Until 19.0.0 the package also owned a `generalisations` Destination that only its packaged generalisation Reflection could write; that name is now an ordinary application Destination name.

An agent may register another Destination with only a name in its complete runtime configuration:

```elixir
runtime_config = %{
  destinations: [%{name: "product-knowledge"}],
  lenses: [],
  reflections: []
}
```

Its logical graph ID is exactly `product-knowledge`, shared by every operator. There is no address or scope syntax: `global/x` is just another literal Destination name, not part of the `global` graph. Names beginning `personal/` or `operator/` are reserved for private or retired logical IDs and cannot be registered as application Destinations.

At the Graphiti boundary, Gralkor encodes each logical ID exactly once as `g_` followed by the lowercase hexadecimal encoding of every original byte. This replaces the former lossy `-` and `/` to `_` normalisation, so old physical graphs are not discovered or migrated automatically. Migrate only from known logical IDs, or re-ingest the source content; an underscore cannot reveal which original logical ID produced it.

Most shared application memory should target the packaged `global` Destination. Register another Destination only when the application needs a separate graph.

## Ontologies belong to writers

Destinations do not own extraction ontologies. Each appending Lens and Reflection Destination output selects the ontology for the information it writes, defaulting to `Gralkor.DefaultOntology`:

```elixir
runtime_config = %{
  destinations: [],
  lenses: [
    %{
      name: "support-cases",
      destination: "global",
      ontology: MyApp.SupportOntology,
      ingestion: MyApp.SupportIngestion
    }
  ],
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
            output: %{"assessment" => "string"}
          }
        ]
      }
    }
  ]
}
```

The packaged `personal-chat` Lens writes with `Gralkor.DefaultOntology`. The package declares no Reflections; each Reflection's Destination output selects its own ontology, defaulting to `Gralkor.DefaultOntology`.

Direct memory addition uses the built-in ontology without Lens authorship. `personal-chat` runs only when explicitly selected and uses the existing Store ingestion process for every supported source kind. Storage marks new direct writes with a terminal ` [gralkor: direct]` marker, then removes that marker from the public source description. User descriptions cannot override the actual writer. Lens and Reflection names reserve both writer delimiters.

Historical ` [lens: operator]` provenance stays intact, and older unmarked episodes remain readable without invented authorship. Destination-only or selector-free search includes these records; a `personal-chat` Lens filter does not relabel or include them. Incomplete Reflection artefacts still require their durable completion marker.

The retired `operator` Destination never falls through to shared-name resolution. Moving `operator/<identifier>` to `personal/<same identifier>` requires the [explicit graph migration](PERSONAL_MEMORY_MIGRATION.md), which preserves stored history and changes physical and stored group identities together. Current public configuration rejects retired names; archival consumer routing must translate separately from immutable snapshots and hashes.

## Search

Search reads registered Destinations and returns everything relevant in one call. With only a query it searches every accessible registered Destination:

```elixir
Gralkor.Client.search(agent_server, %Gralkor.Search{
  operator_id: operator_id,
  query: "What should I remember?"
})
```

That includes the packaged `personal` and `global` Destinations and every application Destination. Only the current operator's logical `personal/<operator id>` graph is searched; other registered Destinations retain their shared logical graph identity.

`%Gralkor.Search{}` has exactly five optional fields besides `operator_id` and `query`:

```elixir
Gralkor.Client.search(agent_server, %Gralkor.Search{
  operator_id: operator_id,
  query: "what changed the parser",
  destinations: ["code"],                  # default: every accessible registered Destination
  writers: ["lens:commits"],               # default: every writer
  excluded_writers: ["unknown"],           # default: none
  entity_types: ["Commit", "Function"],    # default: no filter
  edge_types: ["CHANGES"],                 # default: no filter
  ingested_at: ~U[2026-11-13 00:00:00Z], # default: memory ingested at any time
  dated_at: ~U[2026-11-01 00:00:00Z]     # default: memory dated at any time
})
```

Each distinct Destination is searched once, concurrently, through one Graphiti `search_` call that ranks edges, nodes, and episodes together (Graphiti's `COMBINED_HYBRID_SEARCH_RRF` recipe without its community layer: edges and nodes by BM25 plus cosine similarity with reciprocal rank fusion, episodes by BM25; the query is embedded once). Once the Destination's graph has built its fact and entity vector indexes (created the first time the graph is used), the cosine part reads the nearest candidates from them and applies every restriction below in the same query, falling back to comparing every stored embedding when too few candidates pass or what they would keep lies far down the candidates, where the index ranks least exactly, and when the index has been dropped. A dropping index that FalkorDB still lists as built keeps answering, and the search uses its answers; the search falls back once FalkorDB no longer lists the index, or refuses the lookup because the index is gone, which can happen just after the search read that it was built. Because FalkorDB 4.x answers lookups that run at the same time on one vector index with wrong rows (FalkorDB#2848), the process sends one lookup at a time to each index of each graph, and a lookup whose candidates hold a record twice is not used: the cosine part then compares every stored embedding, under the same restrictions. Another client's lookups on the same FalkorDB can still disturb one, and a disturbed lookup that repeats no record is not recognised. The result is one map per Destination, in selected order:

```elixir
{:ok,
 [
   %{
     destination: "code",
     facts: [
       %{
         fact: "Commit 1a2b changes parse/1",
         relationship: "CHANGES",
         source_node: %{uuid: "...", name: "Commit 1a2b"},
         target_node: %{uuid: "...", name: "parse/1"},
         created_at: "...", valid_at: "...", invalid_at: nil, expired_at: nil,
         sources: [%{id: "...", source_kind: "document", source_description: "git log [lens: commits]", lens: "commits"}]
       }
     ],
     nodes: [%{name: "parse/1", summary: "...", attributes: %{"arity" => "1"}}],
     episodes: [%{content: "...", source_description: "git log", lens: "commits"}]
   }
 ]}
```

Facts, nodes, and episodes each keep Graphiti's relevance order. Every Destination contributes at most fifty facts, twenty nodes, and fifteen episodes (`Gralkor.Search.limits/0`); episodes are whole source documents, so fewer are returned. `entity_types` restricts nodes to those labels and restricts facts to edges whose source *and* target entities both carry one of them (Graphiti applies its label filter to both edge endpoints). `edge_types` restricts facts to those relationship names. Neither filter restricts episodes.

### Writers

Every episode is written by exactly one writer, every fact is produced by the writers of every episode it was drawn from, and every entity by the writers of every episode that mentions it. A search names writers as:

- `lens:<name>` — the registered Lens of that name (resolved from the agent's runtime for `search/2`);
- `reflection:<name>` — the Reflection of that name, whose Destination output stored the memory (any non-blank name; consumer Reflections are not registered in jido_gralkor);
- `direct` — `memory_add` and conversations captured before 18.0.0;
- `unknown` — memory whose writer could not be determined, such as historical unmarked episodes;
- `lens:*` — every Lens; `reflection:*` — every Reflection.

`writers` and `excluded_writers` never add or remove Destinations: every selected Destination is still searched, including each named Lens's own. Within each Destination:

- `writers` keeps only episodes an included writer wrote, facts drawn from such an episode, and entities such an episode mentions; each fact's `sources` keep only included writers' episodes.
- `excluded_writers` leaves out episodes an excluded writer wrote, and facts and entities produced only by excluded writers; a fact or entity another writer also produced stays, so cross-source relationships survive, and its `sources` omit excluded writers' episodes.
- Together, a result is returned only when an included writer produced it and a writer that is not excluded produced it.

`ingested_at` (when memory was ingested) is a `DateTime`: only episodes, facts, and entities ingested (created) at or after it are returned, checked inside the same queries as the writers, before their limits, so older memory cannot use up a limit. A fact keeps the creation time of its first extraction. Any other value raises before any Destination is searched.

`dated_at` (what time memory is dated by its content) is a `DateTime`: only memory whose content is dated at or after it (memory that tells of a time at or after it) is returned, whenever it was ingested. An episode tells of its reference time (the `reference_time` given to `Gralkor.Ingest`, to `Gralkor.Destination.Storage.put_artefact/5`, or on a Reflection invocation, else the time it was written). A fact tells of the time it became true; a fact without one tells of the reference time of the episode it was drawn from, and a fact without either, written before graphiti recorded reference times on facts, tells of its creation time. An entity records no other time, so it is judged by its creation time. The check runs inside the same queries as `ingested_at` and the writers, before their limits. Any other value raises before any Destination is searched.

`ingested_at` and `dated_at` may be given together; every result must pass both. On entities they are the same check, so the later time decides. Which index serves them on Graphiti (FalkorDB 4.22.1):

- The exact fact query (sent when the fact vector index is not built, and when its lookup leaves too few results) reads facts through range indexes: `RELATES_TO.created_at` for `ingested_at`; `valid_at`, `reference_time`, and `created_at` together for `dated_at` (the index on `reference_time` is created when a graph's indexes are built; without it the query scans every fact). With both, only one time is written in the form an index serves and the other is checked on each fact read: `dated_at` when it is the later time and `db.indexes()` shows an `OPERATIONAL` `RELATES_TO` range index over all three of its fields, otherwise `ingested_at`, so a search with both times still reads through `created_at` while FalkorDB rebuilds the `RELATES_TO` index to add `reference_time` after an upgrade from 19.6 or earlier. When `ingested_at` is the later time its read is never wider than the `dated_at` read would be; when `dated_at` is the later, its read also takes facts created before `ingested_at` but dated after `dated_at` (planned or future-dated facts), so it can read more than the `ingested_at` range would.
- The exact entity query reads entities through `Entity.created_at`; with both times FalkorDB reads only the entities the later one admits.
- The fact, entity, and episode full-text queries and the fact and entity vector lookups check the times on each full-text hit or vector candidate. No range index serves them: their cost follows the hits or the 2,000 candidates, not the window.

Times are compared as text: graphiti stores UTC ISO 8601 with `+00:00` and the search sends the bound the same way; a record written with another offset or `Z` would compare wrongly, and graphiti-core 0.31.2 and jido_gralkor write none. Measured numbers are in the CHANGELOG (19.7.0, 19.8.0).

`entity_types` and `edge_types` restrict what remains. A writer named more than once is applied once. Anything other than the forms above raises `ArgumentError` before any Destination is searched, saying whether the writer was included or excluded and naming the value.

Every episode, `RELATES_TO` edge, and `Entity` records its writers in `_gralkor_writers` when it is written; a later episode that adds to an existing fact or mentions an existing entity adds its writer. On FalkorDB the writer checks are part of graphiti's node, edge, and episode full-text queries (Gralkor wraps them once at pool start after a pinned-signature check), applied to each record's own writers before ranking and the per-Destination limits, so other writers cannot take a result place, and a filtered search takes about as long as an unfiltered one however much a writer produced. Memory written before writers were recorded is given them, from its episodes' provenance, the first time its graph instance is built.

```elixir
# General recall without the high-volume commit history the "code-changes" Lens writes to global.
Gralkor.Client.search(agent_server, %Gralkor.Search{
  operator_id: operator_id,
  query: "who owns the settlement worker",
  excluded_writers: ["lens:code-changes"]
})
```

### Facts

A fact record contains its `fact` text, `created_at`, `valid_at`, `invalid_at`, `expired_at`, the edge's `relationship` name, its `source_node` and `target_node` as `%{uuid:, name:}` (so a consumer can render "Commit X CHANGES Function Y"), and `sources`. Each source retains `id`, `source_kind`, and `source_description`, plus `lens`, `reflection`, or `writer: :direct` when its writer is identifiable. Lens and Reflection source descriptions retain their stored provenance markers. Direct source descriptions return the original caller text with the storage-owned terminal marker removed. Missing timestamps remain `nil`. In-memory storage is a deterministic test backend: it wraps stored episode text as a fact record with Lens and source-description attribution rather than performing extraction, so its `relationship`, `source_node`, and `target_node` are `nil`.

### Episodes

Episodes identify their writer where provenance is recorded; historical unmarked episodes remain unattributed. Lens episodes suffix their source description with ` [lens: <Lens name>]`; Reflection episodes use the exact source description `reflection:<Reflection name>`. Lens and Reflection names containing the Lens delimiter are rejected so attribution stays unambiguous. A Lens-written episode:

```elixir
%{content: "...", source_description: "support transcript", lens: "support-cases"}
```

A Reflection-written episode carries its whole artefact as structured fields instead of `content`:

```elixir
%{
  reflection: "generalisations",
  source_description: "reflection:generalisations",
  artefact: %{
    id: "<stable artefact UUID>",
    payload: %{
      "generalisations" => [
        %{"content" => "Use reversible rollouts", "level" => 1, "evolves_from" => []}
      ]
    }
  }
}
```

On Graphiti a Reflection episode also carries `valid_at`, its reference time: the `reference_time` the artefact was stored with (through `Gralkor.Destination.Storage.put_artefact/5`'s `:reference_time` option, or the `reference_time` of the Reflection invocation that delivered it), converted to UTC, else the time of its first stored write. The first stored write fixes it; storing the same artefact again with another reference time or none changes nothing. A write that failed before its claim-fenced transaction committed stored nothing, so it fixes nothing.

A Reflection episode appears only once its extraction has durably completed. Reflection payload keys and values retain their stored shape; Graphiti JSON object keys are strings. Only Reflection-provenanced episode bodies are decoded. Lens-authored documents, Jira records, and even text that happens to look like an artefact remain text in `content`. A malformed completed Reflection body returns `{:error, {:invalid_reflection_artefact, reflection_name}}`; search does not return a manufactured partial response. Private graph identities still require the explicit namespace migration described above.

`Gralkor.Client.search/1,2` never applies model presentation or budgeting. Readable presentation is separate: call `JidoGralkor.MemorySearchPresentation.sections/1` explicitly. `memory_search` and legacy `recall` both use it.

### Readable memory search

`memory_search` returns memory as sections, one string each; `recall` joins the same sections into one text. For example:

```text
Lens: jira
- Payment retries must use an idempotency key. (valid from 2026-10-30 00:00 UTC; source: PAY-142)
- Settlement retried failed requests twice. (valid from 2026-10-02 00:00 UTC to 2026-10-12 00:00 UTC; source: incident review)
- PAY-142: settlement retries double-charged a customer when the worker restarted. (valid from 2026-10-30 00:00 UTC; source: PAY-142)

Reflection: generalisations
- Prefer small, reversible changes to Payments migrations. (valid from 2026-10-29 00:00 UTC)
  level: 2
  evolves_from:
  - Prefer reversible changes to Payments schema migrations.
    level: 1

Reflection: erl
- approach: moved Vacuum to 04:00 (valid from 2026-10-27 00:00 UTC)
  lesson: Keep the jobs apart
  success: true

Source: direct conversation
- user: Can we move the cutover? assistant: Sunday works. (valid from 2026-10-31 00:00 UTC; source: planning call)

Entities in global memory
- settlement worker: Retries failed requests three times.
```

Every memory is one bullet under the heading of whoever wrote it: `Lens: <name>`, `Reflection: <name>`, `Source: direct conversation`, `Source: direct document`, `Source: direct structured record`, `Source: direct` for a direct source without a recorded kind, or `Source: unknown`. A fact with several named sources appears under each distinct source, and the same text appears once under one heading; a memory that is only another memory's first line under that heading, such as the fact extracted from a generalisation, is left out beside it. Entities have no single writer, so they follow every writer section in one `Entities in <Destination> memory` section for each Destination that returned entities: the first line is `name: summary`, or only the name, and each attribute follows on its own indented `key: value` line. An empty search produces one `Memory` section saying `No matching memory.`

`Lens:` sections come first, then `Reflection:`, then `Source:`, each kind in first-appearance order. Inside a section, whole Reflection artefacts come first, then facts, then episodes.

Reflection artefacts and structured-record episodes become readable text without any Reflection-specific code, and keep every field they carry. A payload object with exactly one key, such as `generalisations`, is presented as that key's value, once and only at the outer level, and each item of a top-level list is its own bullet. A bullet's first line is an object's `content` string, or else its first field in alphabetical order as `key: value`. Every other field follows on its own line, two spaces further in: fields that fit on one line (a plain value, or a comma-separated list of plain values) first, in alphabetical order, then nested fields in alphabetical order. A list containing an object becomes `key:` followed by one nested bullet per item, laid out the same way, and a nested object becomes `key:` followed by its own fields. Null, empty strings, empty lists, empty objects, and fields containing only those are left out. Record metadata such as uuids, artefact identifiers, and Destinations never appears. The lineage in `evolves_from` repeats each earlier generalisation's text; the formatter presents what the payload carries.

The first line of a fact or episode ends with when it was true and where it came from: `(valid from <date>)`, or `(valid from <date> to <date>)` once it was invalidated or expired, then `; source: <description>`. Each date is the day and the time in UTC to the minute, as in `2026-11-10 14:32 UTC`; a time recorded at another offset is converted to UTC. The start is when it became true, or when it was recorded if that is missing, and an invalidated fact with no start shows `(valid until <date>)`. A fact drawn from several episodes lists each distinct source description once. A source description never repeats its Lens marker, and one that only names a Reflection is left out because the heading already says so. Any memory is cut only past 4,000 characters, counting all of its lines with their indentation, and `… (truncated)` then ends the last line kept; the dates and source still follow on the first line and do not count toward the cut.

`JidoGralkor.MemorySearchPresentation.sections(results)` is the explicit reusable formatter. It leaves the input unchanged and returns `[%{heading:, text:}]`; `text(sections)` joins them, each heading over its text, separated by blank lines. The `memory_search` action returns `{:ok, %{sections: sections}}`. Consumers can call the structured search API and choose their own formatter instead.

Each section has its own character limit, and no limit applies across sections: a `Lens:` section's text stays within 12,000 characters, a `Reflection:` section's within 8,000, and a `Source:` or `Entities in … memory` section's within 6,000, so every section fits Jido AI's 16,384-character string limit. A section over its limit keeps its memories in order while they fit together with its omission notice, omits the rest whole (a later memory that still fits is kept), and ends with `N more memories omitted (section limit).` One section filling up never removes a memory from another. This is a per-section budget, not pagination. The blank-query short circuit remains an explicit textual NON-RESULT, and errors remain `{:error, reason}`.

### Migrating from 11.x search

- `result_type` is gone: every search returns facts, nodes, and episodes per Destination. Replace `result.fact` / `result.node` / `result.episode` (one flat attributed list) with `result.facts` / `result.nodes` / `result.episodes` inside each Destination map.
- `lenses` was removed in 12.0.0, returned in 13.0.0, and was removed again in 17.0.0 with `excluded_lenses`: include `writers: ["lens:<name>"]` or exclude `excluded_writers: ["lens:<name>"]` instead (see Writers above).
- `result_type: :artefacts` and `artefact_id` are gone: Reflection artefacts arrive whole in `episodes` as `artefact: %{id:, payload:}`; match the id there.
- `max_results` is gone: every Destination returns at most 50 facts, 20 nodes, and 15 episodes (`Gralkor.Search.limits/0`).
- `limits` (added in 16.1.0) was removed in 17.0.0: every Destination returns at most 50 facts, 20 nodes, and 15 episodes.
- Setting any removed field raises `ArgumentError` naming the field with this guidance.
- `memory_search` lost its `lenses` parameter; keep `destinations`. Read `action_result.sections`, each `%{heading:, text:}`; treat each `text` as readable text and never `Jason.decode!/1` it.

Jido AI 2.3.0 serializes the small action envelope containing the sections. One decode of a model tool message yields `%{"ok" => true, "result" => %{"sections" => [%{"heading" => heading, "text" => text}]}}`. Every section's text stays below the released sanitizer's 16,384-character string limit, so nested payload depth, collection sizes, and domain-key redaction do not affect the presentation. No framework patch or fork is required.
