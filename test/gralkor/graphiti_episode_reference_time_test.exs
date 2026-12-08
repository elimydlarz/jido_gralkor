defmodule Gralkor.GraphitiEpisodeReferenceTimeTest do
  use ExUnit.Case, async: false

  @moduletag :integration

  alias Gralkor.GraphitiPool

  setup_all do
    {:ok, _applications} = Application.ensure_all_started(:pythonx)
    :ok
  end

  describe "when add_episode receives a reference time" do
    test "then Graphiti receives that time in UTC as the episode's reference time" do
      {pid, graphiti} = start_recording_pool()
      told_of = DateTime.new!(~D[2025-11-10], ~T[18:32:05.250000], "Etc/UTC")
      at_offset = %{told_of | utc_offset: 4 * 3600, zone_abbr: "+04", time_zone: "Etc/GMT-4"}
      at_offset = %{at_offset | hour: 22}

      assert :ok =
               GraphitiPool.add_episode(pid, "global", "fact", "notes", nil,
                 reference_time: at_offset
               )

      assert added_reference_time(graphiti) == "2025-11-10T18:32:05.250000+00:00"
      GenServer.stop(pid)
    end
  end

  describe "when add_episode receives no reference time" do
    test "then Graphiti receives the time of the write as the episode's reference time" do
      {pid, graphiti} = start_recording_pool()
      before = DateTime.utc_now()

      assert :ok = GraphitiPool.add_episode(pid, "global", "fact", "notes", nil)

      {:ok, received, 0} = DateTime.from_iso8601(added_reference_time(graphiti))
      assert DateTime.compare(received, before) != :lt
      assert DateTime.compare(received, DateTime.utc_now()) != :gt
      GenServer.stop(pid)
    end
  end

  describe "if add_episode receives a reference time that is not a date and time with a time zone" do
    test "then an argument error names the reference time and its rejected value" do
      {pid, _graphiti} = start_recording_pool()

      for value <- rejected_reference_times() do
        error =
          assert_raise ArgumentError, fn ->
            GraphitiPool.add_episode(pid, "global", "fact", "notes", nil, reference_time: value)
          end

        assert error.message =~ "reference_time"
        assert error.message =~ inspect(value)
      end

      GenServer.stop(pid)
    end

    test "and Graphiti receives no episode" do
      {pid, graphiti} = start_recording_pool()

      for value <- rejected_reference_times() do
        assert_raise ArgumentError, fn ->
          GraphitiPool.add_episode(pid, "global", "fact", "notes", nil, reference_time: value)
        end
      end

      assert decode(graphiti, "g.added") == nil
      GenServer.stop(pid)
    end
  end

  defp rejected_reference_times do
    ["2025-11-10T18:32:00Z", ~N[2025-11-10 18:32:00], ~D[2025-11-10]]
  end

  defp added_reference_time(graphiti) do
    decode(graphiti, "g.added['reference_time'].isoformat()")
  end

  defp start_recording_pool do
    {graphiti, _} =
      Pythonx.eval(
        """
        class _Episode:
            uuid = "episode-123"

        class _Result:
            episode = _Episode()

        class _Driver:
            async def execute_query(self, query, **kwargs):
                return [], None, None

        class _Graphiti:
            def __init__(self):
                self.driver = _Driver()
                self.added = None

            async def add_episode(self, **kwargs):
                self.added = kwargs
                return _Result()

        _Graphiti()
        """,
        %{}
      )

    opts = [
      name: nil,
      table: :"reference_time_pool_#{System.unique_integer([:positive])}",
      falkordb_spec: {:embedded, "/tmp/never_used"},
      construct_falkor_db: fn _spec -> :stub_falkor_db end,
      construct_shared_clients: fn _spec ->
        %{llm_client: nil, embedder: nil, cross_encoder: nil}
      end,
      construct_instance: fn _db, _shared, _group_id -> graphiti end,
      initialise_instance: fn _instance -> :ok end,
      warmup: false,
      install_loop_fn: &Gralkor.Python.install_async_runtime/0
    ]

    {:ok, pid} = GraphitiPool.start_link(opts)
    {pid, graphiti}
  end

  defp decode(graphiti, expression) do
    {value, _} = Pythonx.eval(expression, %{"g" => graphiti})
    Pythonx.decode(value)
  end
end
