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

  describe "when add_episode receives a reference time with an episode identifier" do
    test "then the episode created under that identifier is valid at that time in UTC" do
      {pid, graphiti} = start_identity_pool()
      at_offset = DateTime.new!(~D[2025-11-10], ~T[22:32:05.250000], "Etc/UTC")
      at_offset = %{at_offset | utc_offset: 4 * 3600, zone_abbr: "+04", time_zone: "Etc/GMT-4"}

      assert :ok =
               GraphitiPool.add_episode(pid, "global", "fact", "notes", nil,
                 uuid: "timed-episode",
                 reference_time: at_offset
               )

      assert stored_valid_at(graphiti, "timed-episode") == "2025-11-10T18:32:05.250000+00:00"
      GenServer.stop(pid)
    end
  end

  describe "when add_episode receives no reference time with an episode identifier" do
    test "then the episode created under that identifier is valid at the time of the write" do
      {pid, graphiti} = start_identity_pool()
      before = DateTime.utc_now()

      assert :ok =
               GraphitiPool.add_episode(pid, "global", "fact", "notes", nil,
                 uuid: "untimed-episode"
               )

      {:ok, valid_at, 0} = DateTime.from_iso8601(stored_valid_at(graphiti, "untimed-episode"))
      assert DateTime.compare(valid_at, before) != :lt
      assert DateTime.compare(valid_at, DateTime.utc_now()) != :gt
      GenServer.stop(pid)
    end
  end

  describe "when add_episode repeats an episode identifier whose episode exists without durable extraction completion" do
    test "then Graphiti receives the stored episode's valid time as the reference time when the repeat supplies a reference time" do
      {pid, graphiti} = start_identity_pool(fail_first_extraction: true)
      first = ~U[2025-11-10 18:32:05Z]

      assert {:error, {:python, "RuntimeError: response failed after episode save"}} =
               GraphitiPool.add_episode(pid, "global", "fact", "notes", nil,
                 uuid: "resumed-episode",
                 reference_time: first
               )

      assert :ok =
               GraphitiPool.add_episode(pid, "global", "fact", "notes", nil,
                 uuid: "resumed-episode",
                 reference_time: ~U[2026-01-01 00:00:00Z]
               )

      assert decode(graphiti, "[t.isoformat() for t in g.reference_times]") == [
               "2025-11-10T18:32:05+00:00",
               "2025-11-10T18:32:05+00:00"
             ]

      GenServer.stop(pid)
    end

    test "and Graphiti receives the time of the repeat as the reference time when the repeat supplies none" do
      {pid, graphiti} = start_identity_pool(fail_first_extraction: true)

      assert {:error, {:python, "RuntimeError: response failed after episode save"}} =
               GraphitiPool.add_episode(pid, "global", "fact", "notes", nil,
                 uuid: "resumed-episode",
                 reference_time: ~U[2025-11-10 18:32:05Z]
               )

      before = DateTime.utc_now()

      assert :ok =
               GraphitiPool.add_episode(pid, "global", "fact", "notes", nil,
                 uuid: "resumed-episode"
               )

      [_first, resumed] = decode(graphiti, "[t.isoformat() for t in g.reference_times]")
      {:ok, resumed, 0} = DateTime.from_iso8601(resumed)
      assert DateTime.compare(resumed, before) != :lt
      assert DateTime.compare(resumed, DateTime.utc_now()) != :gt
      assert stored_valid_at(graphiti, "resumed-episode") == "2025-11-10T18:32:05+00:00"
      GenServer.stop(pid)
    end

    test "and the episode keeps its valid time" do
      {pid, graphiti} = start_identity_pool(fail_first_extraction: true)

      assert {:error, {:python, _}} =
               GraphitiPool.add_episode(pid, "global", "fact", "notes", nil,
                 uuid: "resumed-episode",
                 reference_time: ~U[2025-11-10 18:32:05Z]
               )

      assert :ok =
               GraphitiPool.add_episode(pid, "global", "fact", "notes", nil,
                 uuid: "resumed-episode",
                 reference_time: ~U[2026-01-01 00:00:00Z]
               )

      assert stored_valid_at(graphiti, "resumed-episode") == "2025-11-10T18:32:05+00:00"
      GenServer.stop(pid)
    end
  end

  describe "when add_episode repeats an episode identifier whose extraction is complete" do
    test "then the add succeeds without extraction, whatever reference time or none the repeat supplies" do
      {pid, graphiti} = start_identity_pool()

      assert :ok =
               GraphitiPool.add_episode(pid, "global", "fact", "notes", nil,
                 uuid: "complete-episode",
                 reference_time: ~U[2025-11-10 18:32:05Z]
               )

      assert :ok =
               GraphitiPool.add_episode(pid, "global", "fact", "notes", nil,
                 uuid: "complete-episode",
                 reference_time: ~U[2026-01-01 00:00:00Z]
               )

      assert :ok =
               GraphitiPool.add_episode(pid, "global", "fact", "notes", nil,
                 uuid: "complete-episode"
               )

      assert decode(graphiti, "g.extractions") == 1
      GenServer.stop(pid)
    end

    test "and the episode keeps its valid time" do
      {pid, graphiti} = start_identity_pool()

      assert :ok =
               GraphitiPool.add_episode(pid, "global", "fact", "notes", nil,
                 uuid: "complete-episode",
                 reference_time: ~U[2025-11-10 18:32:05Z]
               )

      assert :ok =
               GraphitiPool.add_episode(pid, "global", "fact", "notes", nil,
                 uuid: "complete-episode",
                 reference_time: ~U[2026-01-01 00:00:00Z]
               )

      assert stored_valid_at(graphiti, "complete-episode") == "2025-11-10T18:32:05+00:00"
      GenServer.stop(pid)
    end
  end

  # A pool whose Graphiti stands in for extraction but creates and saves the
  # identified episode through graphiti's own EpisodicNode, as graphiti's
  # add_episode does, against an in-process episode store.
  defp start_identity_pool(opts \\ []) do
    {graphiti, _} =
      Pythonx.eval(
        """
        from graphiti_core.errors import NodeNotFoundError

        class _GraphOperations:
            async def episodic_node_get_by_uuid(self, cls, driver, uuid):
                if uuid not in driver.episodes:
                    raise NodeNotFoundError(uuid)
                return driver.episodes[uuid]

            async def episodic_node_save(self, episode, driver):
                driver.episodes[episode.uuid] = episode

        class _Driver:
            def __init__(self):
                self.graph_operations_interface = _GraphOperations()
                self.episodes = {}

        class _IdentityGraphiti:
            def __init__(self, fail_first_extraction):
                self.driver = _Driver()
                self.extractions = 0
                self.reference_times = []
                self.fail_first_extraction = fail_first_extraction

            async def add_episode(self, **kwargs):
                from graphiti_core.nodes import EpisodicNode
                self.extractions += 1
                self.reference_times.append(kwargs['reference_time'])
                episode = await EpisodicNode.get_by_uuid(self.driver, kwargs['uuid'])
                await episode.save(self.driver)
                if self.fail_first_extraction and self.extractions == 1:
                    raise RuntimeError('response failed after episode save')

        _IdentityGraphiti(fail_first_extraction)
        """,
        %{"fail_first_extraction" => Keyword.get(opts, :fail_first_extraction, false)}
      )

    start_pool_for(graphiti)
  end

  defp stored_valid_at(graphiti, uuid) do
    {value, _} =
      Pythonx.eval(
        """
        u = uuid.decode('utf-8') if isinstance(uuid, (bytes, bytearray)) else uuid
        g.driver.episodes[u].valid_at.isoformat()
        """,
        %{"g" => graphiti, "uuid" => uuid}
      )

    Pythonx.decode(value)
  end

  defp clear_completion(graphiti, uuid) do
    Pythonx.eval(
      """
      u = uuid.decode('utf-8') if isinstance(uuid, (bytes, bytearray)) else uuid
      g.driver._gralkor_completed_episode_uuids.discard(u)
      """,
      %{"g" => graphiti, "uuid" => uuid}
    )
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

    start_pool_for(graphiti)
  end

  defp start_pool_for(graphiti) do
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
