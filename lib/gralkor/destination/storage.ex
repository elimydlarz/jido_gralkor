defmodule Gralkor.Destination.Storage do
  @moduledoc false

  alias Gralkor.Destination
  alias Gralkor.Artefact

  @typedoc "What one Destination contributes to a search, each kind in relevance order."
  @type search_result :: %{facts: [map()], nodes: [map()], episodes: [map()]}

  @doc """
  Searches one Destination for facts, nodes, and episodes together.

  Options: `:limits` (`%{facts:, nodes:, episodes:}`, required), `:entity_types`,
  `:edge_types`, `:writers`, and `:excluded_writers` (optional lists of writer
  names, see `Gralkor.Search`), `:since`, and `:happened_since` (optional
  `DateTime`s). Included `:writers` restrict every kind to what those writers
  produced before ranking and limits; `:excluded_writers` leave out, before
  ranking and limits, the excluded writers' episodes and the facts and
  entities only they produced; `:since` keeps, before ranking and limits, only
  the episodes, facts, and entities created at or after it; `:happened_since`
  keeps, before ranking and limits, only memory that tells of a time at or
  after it (an episode's reference time, a fact's `valid_at`, else its
  episode's reference time, else its creation time, an entity's creation
  time). Both may be given; each result must pass both.
  """
  @callback search(
              Destination.t(),
              operator_id :: String.t(),
              query :: String.t(),
              keyword()
            ) :: {:ok, search_result()} | {:error, term()}

  @callback put_artefact(map(), String.t(), String.t(), Artefact.t()) ::
              :ok | {:error, term()}

  @doc """
  Stores an artefact with storage options. The only option is
  `:reference_time`, a `DateTime` the artefact's content tells of, which the
  storage records as the stored episode's reference time. It is called only
  when a reference time is given; a put without one uses `put_artefact/4`.
  """
  @callback put_artefact(map(), String.t(), String.t(), Artefact.t(), keyword()) ::
              :ok | {:error, term()}

  @callback get_artefact(map(), String.t(), String.t(), String.t()) ::
              {:ok, Artefact.t()} | {:error, term()}

  @optional_callbacks put_artefact: 4, put_artefact: 5, get_artefact: 4

  def search(destination, operator_id, query, opts) do
    configured_storage().search(destination, operator_id, query, opts)
  end

  @doc """
  Stores an artefact at a Reflection's Destination output.

  Options: `:storage` (a storage module, default the configured
  `:destination_storage`) and `:reference_time`, an optional `DateTime` (a
  date and time with a time zone) the artefact's content tells of. With a
  reference time the storage receives it through `put_artefact/5` and dates
  the stored episode by it; on Graphiti it becomes the episode's `valid_at`
  and the `reference_time` of the facts drawn from it, and relative dates in
  the content are resolved against it. Without one (or with `nil`), the
  storage receives `put_artefact/4`, as before 19.8.0, and the episode is
  dated by the time of the write. Any other value raises `ArgumentError`
  naming `reference_time` before anything is written. A storage that does not
  export `put_artefact/5` returns
  `{:error, {:reference_time_unsupported, storage}}` for a put with a
  reference time and receives nothing.
  """
  def put_artefact(output, reflection_name, operator_id, artefact, opts \\ []) do
    storage = storage(opts)

    case Keyword.get(opts, :reference_time) do
      nil ->
        storage.put_artefact(output, reflection_name, operator_id, artefact)

      reference_time ->
        Gralkor.Ingest.validate_reference_time!(reference_time)

        with :ok <- reference_time_support(storage: storage) do
          storage.put_artefact(output, reflection_name, operator_id, artefact,
            reference_time: reference_time
          )
        end
    end
  end

  @doc """
  Whether a storage can store an artefact with a reference time: `:ok` when
  the storage (`:storage`, else the configured `:destination_storage`)
  exports `put_artefact/5`, otherwise
  `{:error, {:reference_time_unsupported, storage}}`. `JidoGralkor.Runtime`
  asks it when a Reflection invocation carrying `reference_time` is
  submitted, so such an invocation is refused before production starts.
  """
  def reference_time_support(opts \\ []) do
    storage = storage(opts)

    if Code.ensure_loaded?(storage) and function_exported?(storage, :put_artefact, 5) do
      :ok
    else
      {:error, {:reference_time_unsupported, storage}}
    end
  end

  def get_artefact(output, reflection_name, operator_id, artefact_id, opts \\ []) do
    storage(opts).get_artefact(output, reflection_name, operator_id, artefact_id)
  end

  defp storage(opts), do: Keyword.get(opts, :storage, configured_storage())

  defp configured_storage do
    Application.get_env(
      :jido_gralkor,
      :destination_storage,
      Gralkor.Destination.Storage.Graphiti
    )
  end
end
