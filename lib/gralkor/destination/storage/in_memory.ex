defmodule Gralkor.Destination.Storage.InMemory do
  @moduledoc false
  @behaviour Gralkor.Destination.Storage

  use Agent

  alias Gralkor.Destination
  alias Gralkor.Lens.Storage.InMemory, as: LensStorage
  alias Gralkor.Search

  def start_link(opts \\ []),
    do: Agent.start_link(fn -> %{} end, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def put_artefact(output, reflection_name, operator_id, artefact),
    do: put_artefact(output, reflection_name, operator_id, artefact, [])

  # The first write of an artefact fixes its reference time: a repeated equal
  # write keeps the stored entry, whatever reference time or none it carries.
  @impl true
  def put_artefact(output, reflection_name, operator_id, artefact, opts) when is_list(opts) do
    graph_id = Destination.graph_id(output.destination, operator_id)
    reference_time = Keyword.get(opts, :reference_time)
    Gralkor.Ingest.validate_reference_time!(reference_time)

    Agent.get_and_update(__MODULE__, fn state ->
      entries = Map.get(state, graph_id, [])

      case Enum.find(entries, &(&1.artefact.id == artefact.id)) do
        nil ->
          entry = %{
            artefact: artefact,
            reflection: reflection_name,
            stored_at: DateTime.utc_now(),
            reference_time: reference_time
          }

          {:ok, Map.put(state, graph_id, entries ++ [entry])}

        %{artefact: ^artefact} ->
          {:ok, state}

        _entry ->
          {{:error, {:artefact_conflict, artefact.id}}, state}
      end
    end)
  end

  @impl true
  def get_artefact(output, _reflection_name, operator_id, artefact_id) do
    graph_id = Destination.graph_id(output.destination, operator_id)

    Agent.get(__MODULE__, fn state ->
      case Enum.find(Map.get(state, graph_id, []), &(&1.artefact.id == artefact_id)) do
        nil -> {:error, :not_found}
        entry -> {:ok, entry.artefact}
      end
    end)
  end

  @impl true
  def search(destination, operator_id, _query, opts) do
    limits = Keyword.fetch!(opts, :limits)
    included = Keyword.get(opts, :writers, [])
    excluded = Keyword.get(opts, :excluded_writers, [])
    since = Keyword.get(opts, :since)
    happened_since = Keyword.get(opts, :happened_since)
    admitted? = &Search.admitted?([&1], included, excluded)
    in_time? = &(stored_since?(&1, since) and happened_since?(&1, happened_since))

    episodes =
      destination
      |> Destination.graph_id(operator_id)
      |> LensStorage.episodes()
      |> Enum.filter(&(admitted?.(writer(&1)) and in_time?.(&1)))

    reflection_episodes =
      destination
      |> artefact_entries(operator_id)
      |> Enum.filter(&(admitted?.("reflection:" <> &1.reflection) and in_time?.(&1)))
      |> Enum.map(&reflection_episode/1)

    {:ok,
     %{
       facts: episodes |> Enum.take(limits.facts) |> Enum.map(&fact/1),
       nodes: [],
       episodes:
         Enum.take(reflection_episodes ++ Enum.map(episodes, &episode_result/1), limits.episodes)
     }}
  end

  defp stored_since?(_stored, nil), do: true

  defp stored_since?(%{stored_at: stored_at}, since),
    do: DateTime.compare(stored_at, since) != :lt

  defp happened_since?(_stored, nil), do: true

  defp happened_since?(stored, happened_since) do
    told_of = Map.get(stored, :reference_time) || stored.stored_at
    DateTime.compare(told_of, happened_since) != :lt
  end

  defp writer(%{lens: lens}), do: "lens:" <> lens
  defp writer(%{writer: :direct}), do: "direct"
  defp writer(%{reflection: reflection}), do: "reflection:" <> reflection
  defp writer(_episode), do: "unknown"

  defp episode_result(episode),
    do:
      Map.take(episode, [:content, :source_kind, :lens, :reflection, :writer, :source_description])

  defp fact(episode) do
    %{
      fact: episode.content,
      relationship: nil,
      source_node: nil,
      target_node: nil,
      sources: [
        Map.take(episode, [:id, :source_kind, :lens, :reflection, :writer, :source_description])
      ]
    }
  end

  defp reflection_episode(%{artefact: artefact, reflection: reflection}) do
    %{
      artefact: Map.from_struct(artefact),
      source_description: "reflection:#{reflection}",
      reflection: reflection
    }
  end

  defp artefact_entries(destination, operator_id) do
    if Process.whereis(__MODULE__) do
      graph_id = Destination.graph_id(destination, operator_id)
      Agent.get(__MODULE__, &Map.get(&1, graph_id, []))
    else
      []
    end
  end
end
