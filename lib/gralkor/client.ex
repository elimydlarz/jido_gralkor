defmodule Gralkor.Client do
  @moduledoc """
  Public entry point and adapter port for Gralkor memory.

  Named Lens operations use `ingest/1`; `search/1` reads registered Destinations
  and may include or exclude writers. Ingestion resolves a Lens and invokes
  its ingestion process with a Lens-bound store. Lenses and Reflections reference
  first-class Destinations, each of which names one graph. Lenses select the
  ontology for their writes; Reflection Destination outputs select it for
  runtime-delivered
  artefacts. The runtime-targeted arities resolve names from one consuming
  AgentServer's atomic configuration snapshot. `reflect/5` admits an invocation
  without waiting for production and reports its terminal result through the
  supplied callback. With empty selectors, search runs every
  accessible registered Destination concurrently and returns episodes from
  direct, Lens, and Reflection writers. Destinations and included writers are
  each ORed and ANDed with each other; included writers restrict episodes,
  facts, and nodes before ranking, and excluded writers leave out what only
  they produced, also before ranking (see `Gralkor.Search`). Each
  result identifies its Destination and carries its facts, nodes, and episodes.
  Direct episodes retain their source without Lens or Reflection authorship;
  real Lens and Reflection records retain their named writer. Historical
  unmarked and operator-labelled records remain readable without an active
  operator Lens.

  The low-level adapter ports are `recall/4`, `memory_add/3` or `/4`,
  `build_indices/0`, and `build_communities/1`.
  Logical graph IDs are encoded exactly once as `g_` plus the lowercase
  hexadecimal encoding of every original byte (`sanitize_group_id/1`).
  The `personal` Destination resolves to `personal/<operator id>`; other
  registered Destinations resolve to their exact shared names. Retired
  `operator` inputs require an explicit migration and never become shared
  private-memory graphs.

  The concrete adapter is resolved from `Application.get_env(:jido_gralkor, :client)`;
  defaults to `Gralkor.Client.Native` (in-process via Pythonx). Tests swap in
  `Gralkor.Client.InMemory`.

  No `health_check/0` — the embedded runtime is ready by the time
  `Application.start/2` returns; runtime failures surface from the next call.
  """

  @type group_id :: String.t()
  @type session_id :: String.t()
  @type agent_name :: String.t()
  @type messages :: [Gralkor.Message.t()]
  @type user_name :: String.t()
  @type search_result :: Gralkor.Search.result()
  @type runtime_owner :: pid()

  alias Gralkor.Ingest
  alias Gralkor.IngestedRepresentation
  alias Gralkor.Destination.Registry, as: DestinationRegistry
  alias Gralkor.Lens
  alias Gralkor.Lens.Ingestion.Store, as: StoreIngestion
  alias Gralkor.Lens.Store
  alias Gralkor.Destination.Storage, as: DestinationStorage
  alias Gralkor.Search
  alias JidoGralkor.Runtime

  @callback recall(group_id(), agent_name(), session_id() | nil, query :: String.t()) ::
              {:ok, String.t()} | {:error, term()}
  @callback memory_add(
              group_id(),
              content :: String.t(),
              source_description :: String.t() | nil
            ) ::
              :ok | {:error, term()}
  @callback memory_add(
              group_id(),
              content :: String.t() | map() | list(),
              source_description :: String.t() | nil,
              source_kind :: Ingest.source_kind()
            ) ::
              :ok | {:error, term()}
  @callback build_indices() :: {:ok, %{status: String.t()}} | {:error, term()}
  @callback build_communities(group_id()) ::
              {:ok, %{communities: non_neg_integer(), edges: non_neg_integer()}}
              | {:error, term()}
  @spec impl() :: module()
  def impl, do: Application.get_env(:jido_gralkor, :client, Gralkor.Client.Native)

  @spec ingest(Ingest.t()) :: :ok | {:error, term()}
  def ingest(%Ingest{} = request) do
    case ingest_with_representation(request) do
      {:ok, _representations} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  @spec ingest(runtime_owner(), Ingest.t()) :: :ok | {:error, term()}
  def ingest(runtime_owner, %Ingest{} = request) do
    case ingest_with_representation(runtime_owner, request) do
      {:ok, _representations} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Admits a Reflection invocation and returns its invocation ID at once.

  The invocation is a map with a non-blank `id` and `operator_id`, optional
  `invocation_context` and `representations`, and an optional
  `reference_time`: the `DateTime` its artefact tells of, with which the
  runtime delivers the artefact on every attempt, so the artefact's episode
  is dated by it rather than by its delivery. A `reference_time` that is not
  a `DateTime` or `nil` raises `ArgumentError` naming `reference_time` before
  admission. When the configured `:destination_storage` implements only
  `put_artefact/4`, an invocation carrying a `reference_time` returns
  `{:error, {:reference_time_unsupported, module}}` at admission, before any
  production starts.
  """
  @spec reflect(runtime_owner(), String.t(), map(), (term() -> any()), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def reflect(runtime_owner, reflection_name, invocation, callback, opts \\ []) do
    Runtime.submit_reflection(runtime_owner, reflection_name, invocation, callback, opts)
  end

  @doc false
  @spec ingest_with_representation(Ingest.t()) ::
          {:ok, [IngestedRepresentation.t()]} | {:error, term()}
  def ingest_with_representation(%Ingest{lens: lens_name} = request) do
    ingest_with_resolved_lens(request, lens!(lens_name))
  end

  @doc false
  @spec ingest_with_representation(runtime_owner(), Ingest.t()) ::
          {:ok, [IngestedRepresentation.t()]} | {:error, term()}
  def ingest_with_representation(_runtime_owner, %Ingest{lens: %Lens{} = lens} = request) do
    ingest_with_resolved_lens(request, lens)
  end

  def ingest_with_representation(runtime_owner, %Ingest{lens: lens_name} = request) do
    ingest_with_resolved_lens(request, Runtime.lens!(runtime_owner, lens_name))
  end

  defp ingest_with_resolved_lens(request, lens) do
    Ingest.validate_operator_id!(request.operator_id)
    Ingest.validate_id!(request.id)
    Ingest.validate_source!(request.source_kind, request.content)
    Ingest.validate_reference_time!(request.reference_time)

    collection_ref = make_ref()
    caller = self()

    store = %Store{
      operator_id: request.operator_id,
      lens: lens,
      source_kind: request.source_kind,
      reference_time: request.reference_time,
      representation_collector: &send(caller, {collection_ref, &1})
    }

    case lens.ingestion.ingest(request, store) do
      :ok ->
        {:ok, collect_representations(collection_ref, [])}

      {:error, _} = error ->
        _discarded = collect_representations(collection_ref, [])
        error
    end
  end

  defp collect_representations(collection_ref, representations) do
    receive do
      {^collection_ref, %IngestedRepresentation{} = representation} ->
        collect_representations(collection_ref, [representation | representations])
    after
      0 -> Enum.reverse(representations)
    end
  end

  @spec search(Search.t()) ::
          {:ok, [search_result()]} | {:error, term()}
  def search(%Search{} = request) do
    _ = registered_lenses!()
    validate_search_request!(request)
    writers = resolve_writers!(:included, request.writers, &lens!/1)
    excluded_writers = resolve_writers!(:excluded, request.excluded_writers, &lens!/1)
    destinations = resolve_search_destinations!(request.destinations)
    search_resolved(request, writers, excluded_writers, destinations)
  end

  @spec search(runtime_owner(), Search.t()) ::
          {:ok, [search_result()]} | {:error, term()}
  def search(runtime_owner, %Search{} = request) do
    validate_search_request!(request)
    validate_writers!(:included, request.writers)
    validate_writers!(:excluded, request.excluded_writers)
    validate_destination_names!(request.destinations)

    {lenses, destinations, excluded_lenses} =
      Runtime.resolve_search!(
        runtime_owner,
        request.writers,
        request.destinations,
        request.excluded_writers
      )

    writers = resolve_writers!(:included, request.writers, &resolved_lens!(lenses, &1))

    excluded_writers =
      resolve_writers!(:excluded, request.excluded_writers, &resolved_lens!(excluded_lenses, &1))

    search_resolved(request, writers, excluded_writers, destinations)
  end

  defp resolved_lens!(lenses, name), do: Enum.find(lenses, &(&1.name == name))

  defp search_resolved(request, writers, excluded_writers, destinations) do
    opts =
      []
      |> put_search_option(:entity_types, request.entity_types)
      |> put_search_option(:edge_types, request.edge_types)
      |> put_search_option(:writers, writers)
      |> put_search_option(:excluded_writers, excluded_writers)
      |> put_search_option(:ingested_at, request.ingested_at)
      |> put_search_option(:dated_at, request.dated_at)
      |> Keyword.put(:limits, Search.limits())

    destinations
    |> Enum.map(fn destination ->
      Task.Supervisor.async_nolink(Gralkor.SearchSupervisor, fn ->
        DestinationStorage.search(destination, request.operator_id, request.query, opts)
      end)
    end)
    |> Task.yield_many(:infinity)
    |> Enum.zip_with(destinations, fn {_task, outcome}, destination ->
      {destination.name, destination_outcome(destination.name, outcome)}
    end)
    |> Enum.reduce_while({:ok, []}, fn
      {destination_name, {:ok, %{facts: facts, nodes: nodes, episodes: episodes}}},
      {:ok, results} ->
        result = %{destination: destination_name, facts: facts, nodes: nodes, episodes: episodes}
        {:cont, {:ok, [result | results]}}

      {_destination_name, {:error, _reason} = error}, _results ->
        {:halt, error}
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      {:error, _} = error -> error
    end
  end

  defp destination_outcome(_destination_name, {:ok, result}), do: result

  defp destination_outcome(destination_name, {:exit, reason}),
    do: {:error, {:destination_search_exited, destination_name, reason}}

  defp put_search_option(opts, _key, []), do: opts
  defp put_search_option(opts, _key, nil), do: opts
  defp put_search_option(opts, key, value), do: Keyword.put(opts, key, value)

  @removed_search_guidance %{
    result_type:
      "every search now returns facts, nodes, and episodes per Destination as " <>
        "%{destination:, facts:, nodes:, episodes:}; remove result_type and read the kind you need",
    artefact_id:
      "Reflection artefacts arrive whole as episodes carrying artefact: %{id:, payload:}; " <>
        "remove artefact_id and match the artefact id in the returned episodes",
    max_results:
      "every Destination returns at most 50 facts, 20 nodes, and 15 episodes " <>
        "(Gralkor.Search.limits/0); remove max_results",
    lenses: "include writers instead: replace lenses: [\"name\"] with writers: [\"lens:name\"]",
    excluded_lenses:
      "exclude writers instead: replace excluded_lenses: [\"name\"] with " <>
        "excluded_writers: [\"lens:name\"]",
    limits:
      "every Destination returns at most 50 facts, 20 nodes, and 15 episodes " <>
        "(Gralkor.Search.limits/0); remove limits"
  }

  defp validate_search_request!(%Search{} = request) do
    Enum.each(Search.removed_fields(), fn {field, version} ->
      unless is_nil(Map.fetch!(request, field)) do
        raise ArgumentError,
              "Gralkor.Search field #{inspect(field)} was removed in #{version} " <>
                "(got #{inspect(Map.fetch!(request, field))}): " <>
                Map.fetch!(@removed_search_guidance, field)
      end
    end)

    validate_type_filter!(:entity_types, request.entity_types)
    validate_type_filter!(:edge_types, request.edge_types)
    validate_ingested_at!(request.ingested_at)
    validate_dated_at!(request.dated_at)
  end

  defp validate_dated_at!(nil), do: :ok
  defp validate_dated_at!(%DateTime{}), do: :ok

  defp validate_dated_at!(dated_at) do
    raise ArgumentError,
          "invalid search dated_at (earliest event time) #{inspect(dated_at)}: " <>
            "it must be a DateTime, a date and time with a time zone"
  end

  defp validate_ingested_at!(nil), do: :ok
  defp validate_ingested_at!(%DateTime{}), do: :ok

  defp validate_ingested_at!(ingested_at) do
    raise ArgumentError,
          "invalid search ingested_at (earliest creation time) #{inspect(ingested_at)}: " <>
            "it must be a DateTime, a date and time with a time zone"
  end

  @writer_selectors ["direct", "unknown", "lens:*", "reflection:*"]

  defp validate_writers!(kind, writers) when is_list(writers) do
    Enum.each(writers, &validate_writer!(kind, &1))
  end

  defp validate_writers!(kind, writers) do
    raise ArgumentError,
          "search #{kind} writers must be a list, got #{inspect(writers)}"
  end

  defp validate_writer!(_kind, writer) when writer in @writer_selectors, do: :ok

  defp validate_writer!(kind, "lens:" <> name = writer) do
    if String.trim(name) == "", do: reject_writer!(kind, writer, "no Lens is named")
  end

  defp validate_writer!(kind, "reflection:" <> name = writer) do
    if String.trim(name) == "", do: reject_writer!(kind, writer, "no Reflection is named")
  end

  defp validate_writer!(kind, writer) do
    reject_writer!(
      kind,
      writer,
      "a writer is \"direct\", \"unknown\", \"lens:*\", \"reflection:*\", " <>
        "\"lens:<registered Lens>\", or \"reflection:<name>\""
    )
  end

  defp reject_writer!(kind, writer, reason) do
    raise ArgumentError, "invalid #{kind} writer #{inspect(writer)}: #{reason}"
  end

  defp resolve_writers!(kind, writers, lens) do
    validate_writers!(kind, writers)

    writers
    |> Enum.map(fn
      "lens:*" = writer ->
        writer

      "lens:" <> name = writer ->
        case resolve_lens(kind, writer, name, lens) do
          %Lens{name: resolved} -> "lens:" <> resolved
          nil -> reject_writer!(kind, writer, "unknown Lens #{inspect(name)}")
        end

      writer ->
        writer
    end)
    |> Enum.uniq()
  end

  defp resolve_lens(kind, writer, name, lens) do
    lens.(name)
  rescue
    error in ArgumentError -> reject_writer!(kind, writer, Exception.message(error))
  end

  @doc false
  def writer_lens_names(writers) when is_list(writers) do
    for "lens:" <> name <- writers, name != "*", do: name
  end

  defp validate_type_filter!(field, values) when is_list(values) do
    Enum.each(values, fn
      value when is_binary(value) ->
        if String.trim(value) == "",
          do: raise(ArgumentError, "invalid search #{field} value #{inspect(value)}")

      value ->
        raise ArgumentError, "invalid search #{field} value #{inspect(value)}"
    end)
  end

  defp validate_type_filter!(field, values),
    do: raise(ArgumentError, "search #{field} must be a list, got #{inspect(values)}")

  defp resolve_search_destinations!([]), do: DestinationRegistry.configured!()

  defp resolve_search_destinations!(names) when is_list(names) do
    validate_destination_names!(names)

    names
    |> Enum.map(&DestinationRegistry.fetch!/1)
    |> Enum.uniq_by(& &1.name)
  end

  defp resolve_search_destinations!(names),
    do: raise(ArgumentError, "search destinations must be a list, got #{inspect(names)}")

  defp validate_destination_names!(names) when is_list(names) do
    Enum.each(names, fn
      name when is_binary(name) ->
        if String.trim(name) == "" do
          raise ArgumentError, "invalid Destination name #{inspect(name)}"
        end

      name ->
        raise ArgumentError, "invalid Destination name #{inspect(name)}"
    end)
  end

  defp validate_destination_names!(names),
    do: raise(ArgumentError, "search destinations must be a list, got #{inspect(names)}")

  @spec lens!(String.t()) :: Lens.t()
  def lens!(name) do
    lenses = registered_lenses!()

    case Enum.find(lenses, fn definition -> Keyword.get(definition, :name) == name end) do
      nil when name in ["operator", "default"] ->
        raise ArgumentError,
              "Lens #{inspect(name)} was retired; use \"personal-chat\" or direct memory_add"

      nil ->
        raise ArgumentError, "unknown Lens #{inspect(name)}"

      definition ->
        resolve_lens(definition)
    end
  end

  defp resolve_lens(definition) do
    %Lens{
      name: Keyword.fetch!(definition, :name),
      destination:
        fetch_lens_destination!(
          Keyword.fetch!(definition, :name),
          Keyword.get(definition, :destination)
        ),
      ontology: Keyword.get(definition, :ontology, Gralkor.DefaultOntology),
      ingestion: Keyword.fetch!(definition, :ingestion)
    }
  end

  defp registered_lenses! do
    case Application.get_env(:jido_gralkor, :lenses, []) do
      lenses when is_list(lenses) ->
        Enum.each(lenses, &validate_lens!/1)
        validate_unique_names!(lenses)

        [
          [
            name: "personal-chat",
            destination: "personal",
            ontology: Gralkor.DefaultOntology,
            ingestion: StoreIngestion
          ]
        ] ++ lenses

      lenses ->
        raise ArgumentError, "Lens registry must be a list, got #{inspect(lenses)}"
    end
  end

  defp validate_lens!(definition) when is_list(definition) do
    unless Keyword.keyword?(definition) do
      raise ArgumentError, "invalid Lens definition #{inspect(definition)}"
    end

    name = Keyword.get(definition, :name)

    unless is_binary(name) and String.trim(name) != "" do
      raise ArgumentError, "invalid Lens name #{inspect(name)}"
    end

    case Enum.find([" [lens: ", " [gralkor: "], &String.contains?(name, &1)) do
      nil ->
        :ok

      delimiter ->
        raise ArgumentError,
              "invalid Lens #{inspect(name)}: name contains reserved provenance syntax #{inspect(delimiter)}"
    end

    if name in ["default", "operator"] do
      raise ArgumentError,
            "invalid Lens #{inspect(name)}: name was retired; use \"personal-chat\" instead"
    end

    if name in ["personal-chat", "global"] do
      raise ArgumentError, "invalid Lens #{inspect(name)}: name is reserved"
    end

    if Keyword.has_key?(definition, :scope) or Keyword.has_key?(definition, :address) do
      raise ArgumentError, "invalid Lens #{inspect(name)}: scope and address are unsupported"
    end

    if Keyword.has_key?(definition, :write) do
      raise ArgumentError,
            "invalid Lens #{inspect(name)}: #{Gralkor.Lens.removed_write_guidance()}"
    end

    validate_lens_settings!(name, definition)
  end

  defp validate_lens!(definition) do
    raise ArgumentError, "invalid Lens definition #{inspect(definition)}"
  end

  defp validate_lens_settings!(name, definition) do
    destination = Keyword.get(definition, :destination)
    ontology = Keyword.get(definition, :ontology, Gralkor.DefaultOntology)
    ingestion = Keyword.get(definition, :ingestion)

    fetch_lens_destination!(name, destination)
    validate_lens_ontology!(name, ontology)

    unless is_atom(ingestion) and Code.ensure_loaded?(ingestion) and
             function_exported?(ingestion, :ingest, 2) do
      raise ArgumentError, "invalid Lens #{inspect(name)} ingestion #{inspect(ingestion)}"
    end
  end

  defp validate_unique_names!(lenses) do
    lenses
    |> Enum.group_by(&Keyword.get(&1, :name))
    |> Enum.find(fn {_name, definitions} -> length(definitions) > 1 end)
    |> case do
      nil -> :ok
      {name, _definitions} -> raise ArgumentError, "duplicate Lens #{inspect(name)}"
    end
  end

  defp fetch_lens_destination!(lens_name, destination_name) do
    unless is_binary(destination_name) and String.trim(destination_name) != "" do
      raise ArgumentError,
            "invalid Lens #{inspect(lens_name)} Destination #{inspect(destination_name)}"
    end

    DestinationRegistry.fetch!(destination_name)
  rescue
    error in ArgumentError ->
      raise ArgumentError,
            "invalid Lens #{inspect(lens_name)} Destination #{inspect(destination_name)}: #{Exception.message(error)}"
  end

  defp validate_lens_ontology!(name, ontology) do
    unless is_atom(ontology) and Code.ensure_loaded?(ontology) and
             function_exported?(ontology, :__ontology__, 0) do
      raise ArgumentError, "invalid Lens #{inspect(name)} ontology #{inspect(ontology)}"
    end

    reserved_kind =
      ontology.__ontology__()
      |> Map.get(:entity_types, [])
      |> Enum.find_value(fn
        %{name: kind} when kind in ["Entity", "Episodic", "Community"] -> kind
        _entity_type -> nil
      end)

    if reserved_kind do
      raise ArgumentError,
            "invalid Lens #{inspect(name)} ontology #{inspect(ontology)}: " <>
              "entity kind #{inspect(reserved_kind)} is reserved by Graphiti"
    end
  end

  @doc false
  @spec personal_graph_id(String.t()) :: String.t()
  def personal_graph_id(operator_id) do
    DestinationRegistry.fetch!("personal")
    |> Gralkor.Destination.graph_id(operator_id)
  end

  @doc false
  @deprecated "Use personal_graph_id/1"
  @spec operator_graph_id(String.t()) :: String.t()
  def operator_graph_id(operator_id), do: personal_graph_id(operator_id)

  @spec sanitize_group_id(String.t()) :: String.t()
  def sanitize_group_id(id) when is_binary(id) do
    "g_" <> Base.encode16(id, case: :lower)
  end
end
