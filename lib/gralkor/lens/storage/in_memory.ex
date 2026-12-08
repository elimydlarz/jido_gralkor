defmodule Gralkor.Lens.Storage.InMemory do
  @moduledoc false

  use GenServer

  @behaviour Gralkor.Lens.Storage

  alias Gralkor.Lens
  alias Gralkor.Destination
  alias Gralkor.Lens.Store

  @type episode :: %{
          required(:content) => String.t(),
          required(:lens) => String.t(),
          required(:source_description) => String.t(),
          required(:stored_at) => DateTime.t(),
          required(:reference_time) => DateTime.t() | nil
        }
  @type key :: String.t()
  @type state :: %{key() => [episode()]}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, %{}, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(state), do: {:ok, state}

  @spec episodes(key()) :: [episode()]
  def episodes(key), do: GenServer.call(__MODULE__, {:episodes, key})

  @impl Gralkor.Lens.Storage
  def add_episode(%Store{} = store, content, source_description) do
    GenServer.call(
      __MODULE__,
      {:add, key(store), episode(content, store, source_description)}
    )
  end

  @impl Gralkor.Lens.Storage
  def search(%Store{} = store, _query, max_results) do
    GenServer.call(__MODULE__, {:search, key(store), max_results})
  end

  @impl true
  def handle_call({:add, key, episode}, _from, state) do
    {:reply, :ok, Map.update(state, key, [episode], &(&1 ++ [episode]))}
  end

  def handle_call({:search, key, max_results}, _from, state) do
    contents = state |> Map.get(key, []) |> Enum.take(max_results) |> Enum.map(& &1.content)
    {:reply, {:ok, contents}, state}
  end

  def handle_call({:episodes, key}, _from, state) do
    {:reply, Map.get(state, key, []), state}
  end

  @spec episode(String.t(), Store.t(), String.t()) :: episode()
  defp episode(content, %Store{lens: %Lens{name: lens}, reference_time: reference_time}, source),
    do: %{
      content: content,
      lens: lens,
      source_description: source,
      stored_at: DateTime.utc_now(),
      reference_time: reference_time
    }

  defp key(%Store{operator_id: operator_id, lens: %{destination: destination}}),
    do: Destination.graph_id(destination, operator_id)
end
