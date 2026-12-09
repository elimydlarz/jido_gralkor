defmodule Gralkor.ReflectionCompletionFunctionalTest do
  use ExUnit.Case, async: false

  alias Gralkor.Client
  alias Gralkor.GraphitiPool
  alias Gralkor.Reflection
  alias Gralkor.Artefact
  alias Gralkor.Reflection.ChainOfThought
  alias Gralkor.Search

  @moduletag :functional

  defmodule LoseFirstGraphitiResponseStore do
    use Agent

    alias Gralkor.Destination.Storage.Graphiti

    def start_link(test_pid), do: Agent.start_link(fn -> {test_pid, true} end, name: __MODULE__)

    def get_artefact(output, reflection_name, operator_id, artefact_id),
      do: Graphiti.get_artefact(output, reflection_name, operator_id, artefact_id)

    def put_artefact(output, reflection_name, operator_id, artefact) do
      with :ok <- Graphiti.put_artefact(output, reflection_name, operator_id, artefact),
           :ok <-
             Gralkor.Destination.Storage.InMemory.put_artefact(
               output,
               reflection_name,
               operator_id,
               artefact
             ) do
        Agent.get_and_update(__MODULE__, fn {test_pid, lose_response?} ->
          send(test_pid, {:graphiti_store_committed, artefact})

          if lose_response? do
            {{:error, :response_lost}, {test_pid, false}}
          else
            {:ok, {test_pid, false}}
          end
        end)
      end
    end
  end

  setup do
    previous =
      for key <- [
            :destinations,
            :destination_storage,
            :reflections,
            :reflection_storage
          ],
          into: %{} do
        {key, Application.get_env(:jido_gralkor, key)}
      end

    on_exit(fn -> Enum.each(previous, fn {key, value} -> restore_env(key, value) end) end)

    start_supervised!(Gralkor.Destination.Storage.InMemory)
    start_supervised!(Gralkor.Lens.Storage.InMemory)
    Application.put_env(:jido_gralkor, :destinations, [[name: "observations"]])

    Application.put_env(
      :jido_gralkor,
      :destination_storage,
      Gralkor.Destination.Storage.InMemory
    )

    reflection = %Reflection{
      name: "review",
      outputs: [
        %{
          kind: :destination,
          destination: %Gralkor.Destination{name: "observations"},
          ontology: Gralkor.DefaultOntology
        }
      ],
      chain_of_thought: %ChainOfThought{
        steps: [
          %ChainOfThought.Step{
            label: "review",
            directions: "Review supplied information.",
            output: %{"summary" => "string"}
          }
        ]
      }
    }

    Application.put_env(:jido_gralkor, :reflections, [reflection])
    {:ok, reflection: reflection}
  end

  setup_all do
    keys =
      Enum.map(
        [
          :fresh,
          :uncertain,
          :failed_extraction,
          :upgrade_partial,
          :preclaim_incomplete,
          :legacy_preclaim_incomplete,
          :shared,
          :reference_time
        ],
        &{__MODULE__, &1}
      )

    Enum.each(keys, &:persistent_term.erase/1)
    on_exit(fn -> Enum.each(keys, &:persistent_term.erase/1) end)
    :ok
  end

  describe "when repeated Destination writes use the same artefact identifier and immutable payload" do
    test "then the first write creates the artefact", %{reflection: reflection} do
      {output, artefact} = in_memory_artefact(reflection)
      assert :ok = put_in_memory(output, reflection, artefact)
      assert {:ok, ^artefact} = get_in_memory(output, reflection, artefact.id)
    end

    test "and every later write reports success without creating another artefact", %{
      reflection: reflection
    } do
      {output, artefact} = in_memory_artefact(reflection)
      assert :ok = put_in_memory(output, reflection, artefact)
      assert :ok = put_in_memory(output, reflection, artefact)
      assert [Map.from_struct(artefact)] == in_memory_search(output, reflection)
    end
  end

  describe "if repeated Destination writes use the same artefact identifier with a conflicting immutable payload" do
    test "then the repeated write is rejected as an artefact conflict", %{reflection: reflection} do
      {output, artefact} = in_memory_artefact(reflection)
      conflicting = %{artefact | payload: %{"summary" => "changed"}}
      assert :ok = put_in_memory(output, reflection, artefact)

      assert {:error, {:artefact_conflict, "stable-id"}} =
               put_in_memory(output, reflection, conflicting)
    end

    test "and the original canonical artefact remains unchanged", %{reflection: reflection} do
      {output, artefact} = in_memory_artefact(reflection)
      conflicting = %{artefact | payload: %{"summary" => "changed"}}
      assert :ok = put_in_memory(output, reflection, artefact)
      assert {:error, _} = put_in_memory(output, reflection, conflicting)
      assert {:ok, ^artefact} = get_in_memory(output, reflection, artefact.id)
    end
  end

  describe "where Graphiti stores a Destination artefact output > when a new artefact is written with its stable identifier" do
    test "then Graphiti creates one episode under a deterministic UUID derived from that artefact identifier" do
      assert_verified(:fresh, &assert_fresh_graphiti_contract/0)
    end

    test "and the episode body contains exactly the artefact identifier and payload" do
      assert_verified(:fresh, &assert_fresh_graphiti_contract/0)
    end

    test "and the episode is stored as a structured record" do
      assert_verified(:fresh, &assert_fresh_graphiti_contract/0)
    end

    test "and Graphiti records durable extraction completion only after every graph effect succeeds" do
      assert_verified(:fresh, &assert_fresh_graphiti_contract/0)
    end
  end

  describe "when Graphiti artefact extraction fails before its claim-fenced transaction commits" do
    test "then canonical lookup and public search report no episode", %{
      reflection: reflection
    } do
      assert_verified(:failed_extraction, &assert_failed_extraction_contract/1, [reflection])
    end

    test "and a later equal write retries extraction from scratch", %{reflection: reflection} do
      assert_verified(:failed_extraction, &assert_failed_extraction_contract/1, [reflection])
    end
  end

  describe "where Graphiti stores a Destination artefact output > when a new artefact is written with a reference time" do
    test "then its episode is valid at that time in UTC" do
      assert_verified(:reference_time, &assert_reference_time_contract/0)
    end
  end

  describe "where Graphiti stores a Destination artefact output > when a new artefact is written without a reference time" do
    test "then its episode is valid at the time of the write" do
      assert_verified(:reference_time, &assert_reference_time_contract/0)
    end
  end

  describe "where Graphiti stores a Destination artefact output > when an artefact is written again with another reference time or none > while its first write's extraction completed" do
    test "then the write succeeds and its episode keeps the reference time of its first write" do
      assert_verified(:reference_time, &assert_reference_time_contract/0)
    end
  end

  describe "where Graphiti stores a Destination artefact output > when an artefact is written again with another reference time or none > while its first write failed before its claim-fenced transaction committed" do
    test "then the later write is the first stored write and its episode is valid at the later write's reference time" do
      assert_verified(:reference_time, &assert_reference_time_contract/0)
    end
  end

  describe "where Graphiti stores a Destination artefact output > when an artefact is written again with another reference time or none > while its episode exists without durable extraction completion" do
    test "then extraction resumes with the stored episode's reference time and its episode keeps that time" do
      assert_verified(:reference_time, &assert_reference_time_contract/0)
    end
  end

  describe "where Graphiti stores a Destination artefact output > when that artefact is written again after an uncertain response > while durable extraction completion was recorded" do
    test "then Graphiti confirms the existing episode without repeating extraction" do
      assert_verified(:uncertain, &assert_uncertain_response_contract/0)
    end
  end

  describe "where Graphiti stores a Destination artefact output > when that artefact is written again after an uncertain response > while the episode exists but extraction completion was not recorded" do
    test "then canonical lookup retains the exact episode artefact as incomplete rather than reporting success" do
      assert_verified(:preclaim_incomplete, &assert_preclaim_incomplete_contract/1, ["json"])
    end

    test "and public search excludes that incomplete artefact's episode" do
      assert_verified(:preclaim_incomplete, &assert_preclaim_incomplete_contract/1, ["json"])
    end

    test "and Graphiti resumes the normal extraction path before reporting success" do
      assert_verified(:preclaim_incomplete, &assert_preclaim_incomplete_contract/1, ["json"])
    end
  end

  describe "where Graphiti stores a Destination artefact output > when that artefact is written again after an uncertain response" do
    test "then exactly one episode carrying that artefact remains searchable" do
      assert_verified(:uncertain, &assert_uncertain_response_contract/0)
    end
  end

  describe "where Graphiti stores a Destination artefact output > when incomplete episodes rank ahead of a completed artefact within the searched window" do
    test "then they cannot crowd the completed artefact's episode out of the returned episodes" do
      assert_verified(:uncertain, &assert_uncertain_response_contract/0)
    end
  end

  describe "where Graphiti stores a Destination artefact output > when independent application runtimes write the same artefact UUID concurrently" do
    @tag timeout: 120_000
    test "then a graph uniqueness constraint exists before UUID claim admission" do
      assert_verified(:shared, &assert_shared_graph_claim_contract/0)
    end

    @tag timeout: 120_000
    test "and graph-backed admission serializes extraction across runtimes" do
      assert_verified(:shared, &assert_shared_graph_claim_contract/0)
    end

    @tag timeout: 120_000
    test "and equal payloads converge while conflicting payloads are rejected" do
      assert_verified(:shared, &assert_shared_graph_claim_contract/0)
    end
  end

  describe "where Graphiti stores a Destination artefact output > when independent application runtimes write the same artefact UUID concurrently > while a claim lease changes owner" do
    @tag timeout: 120_000
    test "then graph-server time determines expiry" do
      assert_verified(:shared, &assert_shared_graph_claim_contract/0)
    end

    @tag timeout: 120_000
    test "and the episode plus every derived node and edge persist in one claim-fenced graph transaction" do
      assert_verified(:shared, &assert_shared_graph_claim_contract/0)
    end

    @tag timeout: 120_000
    test "and each derived entity node's entity types persist only as graph labels" do
      assert_verified(:shared, &assert_shared_graph_claim_contract/0)
    end

    @tag timeout: 120_000
    test "and loss of ownership aborts that transaction before any graph effect commits" do
      assert_verified(:shared, &assert_shared_graph_claim_contract/0)
    end

    @tag timeout: 120_000
    test "and the completion marker is fenced by the current claim generation" do
      assert_verified(:shared, &assert_shared_graph_claim_contract/0)
    end

    @tag timeout: 120_000
    test "and a stale owner cannot mutate or finish the artefact output" do
      assert_verified(:shared, &assert_shared_graph_claim_contract/0)
    end
  end

  describe "where Graphiti stores a Destination artefact output > when independent application runtimes write the same artefact UUID concurrently > while extraction outlasts one claim lease" do
    @tag timeout: 120_000
    test "then the owner keeps its claim by renewing the lease" do
      assert_verified(:shared, &assert_shared_graph_claim_contract/0)
    end

    @tag timeout: 120_000
    test "and no other runtime acquires the claim while it is renewed" do
      assert_verified(:shared, &assert_shared_graph_claim_contract/0)
    end
  end

  describe "where Graphiti stores a Destination artefact output > when upgrading from an unmarked pre-completion-marker artefact" do
    test "then it remains hidden until an explicit replay or migration establishes durable extraction completion" do
      assert_verified(:legacy_preclaim_incomplete, &assert_preclaim_incomplete_contract/1, [
        "text"
      ])
    end

    test "and upgrade behavior does not expose a possibly partial episode as completed" do
      assert_verified(:upgrade_partial, &assert_upgrade_partial_contract/0)
    end
  end

  describe "where in-memory Destination storage receives an artefact output > when the same artefact is written repeatedly" do
    test "then exactly one copy remains searchable in its original insertion position", %{
      reflection: reflection
    } do
      {output, artefact} = in_memory_artefact(reflection)
      other = Artefact.new("other-id", %{"summary" => "other"})
      assert :ok = put_in_memory(output, reflection, artefact)
      assert :ok = put_in_memory(output, reflection, other)
      assert :ok = put_in_memory(output, reflection, artefact)

      assert [Map.from_struct(artefact), Map.from_struct(other)] ==
               in_memory_search(output, reflection)
    end
  end

  defp assert_fresh_graphiti_contract do
    reflection = hd(Application.fetch_env!(:jido_gralkor, :reflections))
    output = Enum.find(reflection.outputs, &(&1.kind == :destination))
    artefact_id = Artefact.id_for("operator-one", "ingestion-one", "review")
    artefact = Artefact.new(artefact_id, %{"summary" => "stored"})

    {_pool, graphiti} =
      start_embedded_graphiti_pool(:reflection_fresh_graphiti, """
      class FreshGraphitiContract:
          def __init__(self):
              self.driver = FalkorDriver(falkor_db=database, database=gid)
              self.extractions = 0
              self.sources = []
              self.fail_next_effect = True

          async def add_episode(self, **kwargs):
              from datetime import datetime, timezone
              from graphiti_core.edges import EntityEdge, EpisodicEdge
              from graphiti_core.graphiti import add_nodes_and_edges_bulk
              from graphiti_core.nodes import EntityNode, EpisodicNode
              self.extractions += 1
              self.sources.append(kwargs['source'].value)
              episode = await EpisodicNode.get_by_uuid(self.driver, kwargs['uuid'])
              await episode.save(self.driver)
              now = datetime.now(timezone.utc)
              subject = EntityNode(
                  uuid=f'{episode.uuid}-subject',
                  name='subject',
                  group_id=gid,
                  labels=['Topic'],
                  created_at=now,
                  name_embedding=[0.1],
              )
              detail = EntityNode(
                  uuid=f'{episode.uuid}-detail',
                  name='detail',
                  group_id=gid,
                  labels=['Topic'],
                  created_at=now,
                  name_embedding=[0.2],
              )
              mention = EpisodicEdge(
                  uuid=f'{episode.uuid}-mention',
                  group_id=gid,
                  source_node_uuid=episode.uuid,
                  target_node_uuid=subject.uuid,
                  created_at=now,
              )
              relation = EntityEdge(
                  uuid=f'{episode.uuid}-relation',
                  group_id=gid,
                  source_node_uuid=subject.uuid,
                  target_node_uuid=detail.uuid,
                  created_at=now,
                  name='HAS',
                  fact='subject has detail',
                  fact_embedding=[0.3],
                  episodes=[episode.uuid],
              )
              if self.fail_next_effect:
                  self.fail_next_effect = False
                  relation.__dict__['fact_embedding'] = 'not-a-vector'
              await add_nodes_and_edges_bulk(
                  self.driver,
                  [episode],
                  [mention],
                  [subject, detail],
                  [relation],
                  None,
              )
              from graphiti_core.graphiti import AddEpisodeResults
              return AddEpisodeResults(episode=episode, episodic_edges=[mention], nodes=[subject, detail], edges=[relation], communities=[], community_edges=[])

          async def search_(self, query, config=None, group_ids=None, search_filter=None):
              from graphiti_core.nodes import EpisodicNode
              from graphiti_core.search.search_config import SearchResults
              episodes = await EpisodicNode.get_by_group_ids(
                  self.driver,
                  [gid] if group_ids is None else list(group_ids),
                  limit=config.limit if config is not None else None,
              )
              return SearchResults(episodes=episodes)

      FreshGraphitiContract()
      """)

    assert {:error, {:python, _reason}} =
             Gralkor.Destination.Storage.Graphiti.put_artefact(
               output,
               reflection.name,
               "operator-one",
               artefact
             )

    assert fresh_graph_effects(graphiti, artefact_id) == %{
             "complete" => false,
             "subject" => false,
             "detail" => false,
             "mention" => false,
             "relation" => false
           }

    assert :ok =
             Gralkor.Destination.Storage.Graphiti.put_artefact(
               output,
               reflection.name,
               "operator-one",
               artefact
             )

    assert fresh_graph_effects(graphiti, artefact_id) == %{
             "complete" => true,
             "subject" => true,
             "detail" => true,
             "mention" => true,
             "relation" => true
           }

    assert :ok =
             Gralkor.Destination.Storage.Graphiti.put_artefact(
               output,
               reflection.name,
               "operator-one",
               artefact
             )

    {episodes, _} =
      Pythonx.eval(
        """
        import asyncio
        records, _, _ = asyncio._gralkor_run(graphiti.driver.execute_query(
            '''
            MATCH (episode:Episodic)
            RETURN episode.uuid AS uuid,
                   episode.group_id AS group_id,
                   episode.content AS content,
                   episode.source AS source
            '''
        ))
        [[record['uuid'], record['group_id'], record['content'], record['source']] for record in records]
        """,
        %{"graphiti" => graphiti}
      )

    assert [[episode_uuid, group_id, content, "json"]] = Pythonx.decode(episodes)
    assert episode_uuid == Artefact.id_for("operator-one", "ingestion-one", "review")
    assert episode_uuid == artefact_id
    assert group_id == Client.sanitize_group_id("observations")

    assert Jason.decode!(content) == %{
             "id" => artefact_id,
             "payload" => %{"summary" => "stored"}
           }

    {extractions, _} = Pythonx.eval("graphiti.extractions", %{"graphiti" => graphiti})
    assert Pythonx.decode(extractions) == 2

    {sources, _} = Pythonx.eval("graphiti.sources", %{"graphiti" => graphiti})
    assert Pythonx.decode(sources) == ["json", "json"]

    :ok
  end

  # Artefacts written to embedded FalkorDB through the public Destination storage
  # with and without a reference time, then written again. Graphiti stands in
  # for extraction only: it creates and saves the identified episode through
  # graphiti's own EpisodicNode, records the reference time it receives, and
  # fails the first extraction of the artefact whose payload asks it to.
  defp assert_reference_time_contract do
    reflection = hd(Application.fetch_env!(:jido_gralkor, :reflections))
    output = Enum.find(reflection.outputs, &(&1.kind == :destination))
    timed = Artefact.new(Artefact.id_for("operator-one", "timed", "review"), %{"summary" => "t"})

    untimed =
      Artefact.new(Artefact.id_for("operator-one", "untimed", "review"), %{"summary" => "u"})

    failed =
      Artefact.new(Artefact.id_for("operator-one", "failed", "review"), %{"summary" => "fail"})

    resumed =
      Artefact.new(Artefact.id_for("operator-one", "resumed", "review"), %{"summary" => "r"})

    {_pool, graphiti} =
      start_embedded_graphiti_pool(:reflection_reference_time_graphiti, """
      class ReferenceTimeGraphiti:
          def __init__(self):
              self.driver = FalkorDriver(falkor_db=database, database=gid)
              self.reference_times = {}
              self.failed = set()

          async def add_episode(self, **kwargs):
              from graphiti_core.graphiti import AddEpisodeResults, add_nodes_and_edges_bulk
              from graphiti_core.nodes import EpisodicNode
              uid = kwargs['uuid']
              self.reference_times.setdefault(uid, []).append(kwargs['reference_time'].isoformat())
              episode = await EpisodicNode.get_by_uuid(self.driver, uid)
              await episode.save(self.driver)
              if '"fail"' in kwargs['episode_body'] and uid not in self.failed:
                  self.failed.add(uid)
                  raise RuntimeError('extraction failed after episode save')
              await add_nodes_and_edges_bulk(self.driver, [episode], [], [], [], None)
              return AddEpisodeResults(episode=episode, episodic_edges=[], nodes=[], edges=[], communities=[], community_edges=[])

      ReferenceTimeGraphiti()
      """)

    told_of = DateTime.new!(~D[2025-11-10], ~T[22:32:05], "Etc/UTC")
    told_of = %{told_of | utc_offset: 4 * 3600, zone_abbr: "+04", time_zone: "Etc/GMT-4"}

    put =
      &Gralkor.Destination.Storage.put_artefact(output, reflection.name, "operator-one", &1, &2)

    graphiti_storage = [storage: Gralkor.Destination.Storage.Graphiti]

    # A new artefact with a reference time is valid at that time in UTC.
    assert :ok = put.(timed, [reference_time: told_of] ++ graphiti_storage)
    assert stored_valid_at(graphiti, timed.id) == "2025-11-10T18:32:05+00:00"

    # A new artefact without one is valid at the time of the write.
    before = DateTime.utc_now()
    assert :ok = put.(untimed, graphiti_storage)
    {:ok, untimed_at, 0} = DateTime.from_iso8601(stored_valid_at(graphiti, untimed.id))
    assert DateTime.compare(untimed_at, DateTime.truncate(before, :second)) != :lt
    assert DateTime.compare(untimed_at, DateTime.utc_now()) != :gt

    # A completed artefact written again with another time, or none, changes nothing.
    assert :ok = put.(timed, [reference_time: ~U[2026-01-01 00:00:00Z]] ++ graphiti_storage)
    assert :ok = put.(timed, graphiti_storage)
    assert stored_valid_at(graphiti, timed.id) == "2025-11-10T18:32:05+00:00"
    assert received_reference_times(graphiti, timed.id) == ["2025-11-10T18:32:05+00:00"]

    # A first write that failed before its claim-fenced transaction stored nothing,
    # so the next write is the first stored write and its time is used.
    assert {:error, {:python, "RuntimeError: extraction failed after episode save"}} =
             put.(failed, [reference_time: ~U[2025-03-01 09:00:00Z]] ++ graphiti_storage)

    assert :ok = put.(failed, [reference_time: ~U[2025-04-01 09:00:00Z]] ++ graphiti_storage)

    assert received_reference_times(graphiti, failed.id) == [
             "2025-03-01T09:00:00+00:00",
             "2025-04-01T09:00:00+00:00"
           ]

    assert stored_valid_at(graphiti, failed.id) == "2025-04-01T09:00:00+00:00"

    # An episode stored without durable extraction completion (as written before
    # claim-fenced transactions existed) resumes with its stored time.
    seed_unmarked_episode_valid_at(graphiti, resumed, ~U[2025-05-01 09:00:00Z])

    assert :ok = put.(resumed, [reference_time: ~U[2026-01-01 00:00:00Z]] ++ graphiti_storage)
    assert received_reference_times(graphiti, resumed.id) == ["2025-05-01T09:00:00+00:00"]
    assert stored_valid_at(graphiti, resumed.id) == "2025-05-01T09:00:00+00:00"
    :ok
  end

  defp seed_unmarked_episode_valid_at(graphiti, artefact, valid_at) do
    Pythonx.eval(
      """
      import asyncio
      from datetime import datetime, timezone
      decode = lambda value: value.decode('utf-8') if isinstance(value, (bytes, bytearray)) else value
      asyncio._gralkor_run(graphiti.driver.execute_query(
          '''
          CREATE (episode:Episodic {
            uuid: $uuid,
            name: 'unmarked deterministic episode',
            group_id: $group_id,
            source: 'json',
            source_description: 'reflection:review',
            content: $content,
            entity_edges: [],
            created_at: $created_at,
            valid_at: $valid_at
          })
          RETURN episode.uuid AS uuid
          ''',
          uuid=decode(uuid),
          content=decode(content),
          group_id=decode(group_id),
          created_at=datetime.now(timezone.utc),
          valid_at=datetime.fromisoformat(decode(valid_at)),
      ))
      """,
      %{
        "graphiti" => graphiti,
        "uuid" => artefact.id,
        "content" => Jason.encode!(Map.from_struct(artefact)),
        "group_id" => Client.sanitize_group_id("observations"),
        "valid_at" => DateTime.to_iso8601(valid_at)
      }
    )

    assert unmarked_episode?(graphiti, artefact.id)
  end

  defp stored_valid_at(graphiti, uuid) do
    {valid_at, _} =
      Pythonx.eval(
        """
        import asyncio
        from graphiti_core.nodes import EpisodicNode
        uid = uuid.decode('utf-8') if isinstance(uuid, (bytes, bytearray)) else uuid
        asyncio._gralkor_run(EpisodicNode.get_by_uuid(graphiti.driver, uid)).valid_at.isoformat()
        """,
        %{"graphiti" => graphiti, "uuid" => uuid}
      )

    Pythonx.decode(valid_at)
  end

  defp received_reference_times(graphiti, uuid) do
    {times, _} =
      Pythonx.eval(
        """
        uid = uuid.decode('utf-8') if isinstance(uuid, (bytes, bytearray)) else uuid
        graphiti.reference_times.get(uid, [])
        """,
        %{"graphiti" => graphiti, "uuid" => uuid}
      )

    Pythonx.decode(times)
  end

  defp fresh_graph_effects(graphiti, artefact_id) do
    {effects, _} =
      Pythonx.eval(
        """
        import asyncio
        uid = uuid.decode('utf-8') if isinstance(uuid, (bytes, bytearray)) else uuid
        records, _, _ = asyncio._gralkor_run(graphiti.driver.execute_query(
            '''
            OPTIONAL MATCH (episode:Episodic {uuid: $uuid})
            OPTIONAL MATCH (subject:Entity {uuid: $subject})
            OPTIONAL MATCH (detail:Entity {uuid: $detail})
            OPTIONAL MATCH ()-[mention:MENTIONS {uuid: $mention}]->()
            OPTIONAL MATCH ()-[relation:RELATES_TO {uuid: $relation}]->()
            RETURN coalesce(episode._gralkor_extraction_complete, false) AS complete,
                   subject IS NOT NULL AS subject,
                   detail IS NOT NULL AS detail,
                   mention IS NOT NULL AS mention,
                   relation IS NOT NULL AS relation
            ''',
            uuid=uid,
            subject=f'{uid}-subject',
            detail=f'{uid}-detail',
            mention=f'{uid}-mention',
            relation=f'{uid}-relation',
        ))
        records[0]
        """,
        %{"graphiti" => graphiti, "uuid" => artefact_id}
      )

    Pythonx.decode(effects)
  end

  defp start_embedded_graphiti_pool(child_id, graphiti_source) do
    data_dir =
      Path.join(
        System.tmp_dir!(),
        "reflection-graphiti-#{Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)}"
      )

    File.mkdir_p!(data_dir)
    on_exit(fn -> File.rm_rf!(data_dir) end)
    start_supervised!(Gralkor.Python)

    construct_instance = fn database, _shared, group_id ->
      {graphiti, _} =
        Pythonx.eval(
          """
          from graphiti_core.driver.falkordb_driver import FalkorDriver

          gid = group_id.decode('utf-8') if isinstance(group_id, (bytes, bytearray)) else group_id

          #{graphiti_source}
          """,
          %{"database" => database, "group_id" => group_id}
        )

      graphiti
    end

    pool =
      start_supervised!(
        Supervisor.child_spec(
          {GraphitiPool,
           falkordb_spec: {:embedded, data_dir},
           construct_shared_clients: fn _spec ->
             %{llm_client: nil, embedder: nil, cross_encoder: nil}
           end,
           construct_instance: construct_instance,
           initialise_instance: fn _instance -> :ok end,
           warmup: false,
           embedded_falkordb_socket_timeout_ms: 60_000},
          id: child_id
        )
      )

    {pool, GraphitiPool.for(pool, "observations")}
  end

  defp assert_uncertain_response_contract do
    {graphiti, _} =
      Pythonx.eval(
        """
        from graphiti_core.errors import NodeNotFoundError

        class GraphOperations:
            async def episodic_node_get_by_uuid(self, cls, driver, uuid):
                if uuid not in driver.episodes:
                    raise NodeNotFoundError(uuid)
                return driver.episodes[uuid]

            async def episodic_node_save(self, episode, driver):
                driver.episodes[episode.uuid] = episode

        class Driver:
            def __init__(self):
                self.graph_operations_interface = GraphOperations()
                self.episodes = {}

            @property
            def _gralkor_episode_count(self):
                return len(self.episodes)

        class GraphitiContract:
            def __init__(self):
                self.driver = Driver()
                self.extractions = 0

            async def add_episode(self, **kwargs):
                from graphiti_core.nodes import EpisodicNode
                self.extractions += 1
                episode = await EpisodicNode.get_by_uuid(self.driver, kwargs['uuid'])
                await episode.save(self.driver)

            async def search_(self, query, config=None, group_ids=None, search_filter=None):
                from graphiti_core.search.search_config import SearchResults
                groups = set(group_ids or [])
                episodes = [
                    episode for episode in self.driver.episodes.values()
                    if not groups or episode.group_id in groups
                ]
                if query:
                    episodes = [
                        episode for episode in episodes
                        if query.lower() in episode.content.lower()
                    ]
                if config is not None:
                    episodes = episodes[:config.limit]
                return SearchResults(episodes=episodes)

        GraphitiContract()
        """,
        %{}
      )

    start_supervised!(
      Supervisor.child_spec(
        {GraphitiPool,
         table: :gralkor_graphiti_instances,
         falkordb_spec: {:remote, []},
         construct_falkor_db: fn _spec -> :stub_falkor_db end,
         close_falkor_db: fn _database -> :ok end,
         construct_shared_clients: fn _spec ->
           %{llm_client: nil, embedder: nil, cross_encoder: nil}
         end,
         construct_instance: fn _database, _shared, _group -> graphiti end,
         initialise_instance: fn _instance -> :ok end,
         warmup: false,
         install_loop_fn: &Gralkor.Python.install_async_runtime/0},
        id: :reflection_uncertain_graphiti
      )
    )

    start_supervised!({LoseFirstGraphitiResponseStore, self()})
    Application.put_env(:jido_gralkor, :destination_storage, LoseFirstGraphitiResponseStore)

    reflection = hd(Application.fetch_env!(:jido_gralkor, :reflections))
    output = Enum.find(reflection.outputs, &(&1.kind == :destination))
    artefact_id = Artefact.id_for("operator-one", "ingestion-one", "review")
    first = Artefact.new(artefact_id, %{"summary" => "stored"})

    legacy_content =
      Artefact.new(
        artefact_id,
        %{"summary" => "stored"}
      )
      |> Map.from_struct()
      |> Jason.encode!()

    graph_group_id = Client.sanitize_group_id("observations")

    Pythonx.eval(
      """
      from datetime import datetime, timezone
      from graphiti_core.nodes import EpisodeType, EpisodicNode
      body = legacy_content.decode('utf-8') if isinstance(legacy_content, (bytes, bytearray)) else legacy_content
      group_id = group_id.decode('utf-8') if isinstance(group_id, (bytes, bytearray)) else group_id
      graphiti.driver.episodes['legacy-pre-marker'] = EpisodicNode(
          uuid='legacy-pre-marker',
          name='legacy-reflection',
          group_id=group_id,
          labels=[],
          source=EpisodeType.text,
          content=body,
          source_description='reflection:review',
          created_at=datetime.now(timezone.utc),
          valid_at=datetime.now(timezone.utc),
      )
      """,
      %{
        "graphiti" => graphiti,
        "legacy_content" => legacy_content,
        "group_id" => graph_group_id
      }
    )

    assert {:error, :response_lost} =
             Gralkor.Destination.Storage.put_artefact(
               output,
               reflection.name,
               "operator-one",
               first
             )

    assert_receive {:graphiti_store_committed, ^first}, 1_000

    assert :ok =
             Gralkor.Destination.Storage.put_artefact(
               output,
               reflection.name,
               "operator-one",
               first
             )

    assert_receive {:graphiti_store_committed, ^first}, 1_000

    Application.put_env(
      :jido_gralkor,
      :destination_storage,
      Gralkor.Destination.Storage.Graphiti
    )

    Pythonx.eval(
      """
      uid = artefact_id.decode('utf-8') if isinstance(artefact_id, (bytes, bytearray)) else artefact_id
      original = graphiti.driver.episodes[uid]
      partials = {
          f'legacy-unmarked-{index}': original.model_copy(
              update={'uuid': f'legacy-unmarked-{index}'}
          )
          for index in range(10)
      }
      graphiti.driver.episodes = {**partials, **graphiti.driver.episodes}
      """,
      %{"graphiti" => graphiti, "artefact_id" => artefact_id}
    )

    expected = Map.from_struct(first)

    assert {:ok, [%{destination: "observations", episodes: [%{artefact: ^expected}]}]} =
             Client.search(%Search{
               operator_id: "operator-one",
               query: "",
               destinations: ["observations"]
             })

    {proof, _} =
      Pythonx.eval(
        "[len(graphiti.driver.episodes), graphiti.extractions]",
        %{"graphiti" => graphiti}
      )

    assert Pythonx.decode(proof) == [12, 1]

    :ok
  end

  defp assert_failed_extraction_contract(reflection) do
    data_dir =
      Path.join(
        System.tmp_dir!(),
        "reflection-partial-commit-#{Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)}"
      )

    File.mkdir_p!(data_dir)
    on_exit(fn -> File.rm_rf!(data_dir) end)
    start_supervised!(Gralkor.Python)

    construct_instance = fn database, _shared, group_id ->
      {graphiti, _} =
        Pythonx.eval(
          """
          from graphiti_core.driver.falkordb_driver import FalkorDriver

          gid = group_id.decode('utf-8') if isinstance(group_id, (bytes, bytearray)) else group_id

          class EmbeddedGraphitiContract:
              def __init__(self):
                  self.driver = FalkorDriver(falkor_db=database, database=gid)
                  self.extractions = 0

              async def add_episode(self, **kwargs):
                  from graphiti_core.graphiti import add_nodes_and_edges_bulk
                  from graphiti_core.nodes import EpisodicNode
                  self.extractions += 1
                  episode = await EpisodicNode.get_by_uuid(self.driver, kwargs['uuid'])
                  await episode.save(self.driver)
                  if self.extractions == 1:
                      raise RuntimeError('lost after durable episode save')
                  await add_nodes_and_edges_bulk(
                      self.driver,
                      [episode],
                      [],
                      [],
                      [],
                      None,
                  )
                  from graphiti_core.graphiti import AddEpisodeResults
                  return AddEpisodeResults(episode=episode, episodic_edges=[], nodes=[], edges=[], communities=[], community_edges=[])

              async def search_(self, query, config=None, group_ids=None, search_filter=None):
                  from graphiti_core.nodes import EpisodicNode
                  from graphiti_core.search.search_config import SearchResults
                  episodes = await EpisodicNode.get_by_group_ids(
                      self.driver,
                      [gid] if group_ids is None else list(group_ids),
                      limit=config.limit if config is not None else None,
                  )
                  return SearchResults(episodes=episodes)

          EmbeddedGraphitiContract()
          """,
          %{"database" => database, "group_id" => group_id}
        )

      graphiti
    end

    artefact_id = Artefact.id_for("operator-one", "ingestion-one", "review")

    partial_artefact = Artefact.new(artefact_id, %{"summary" => "stored"})

    content = Jason.encode!(Map.from_struct(partial_artefact))

    pool =
      start_supervised!(
        Supervisor.child_spec(
          {GraphitiPool,
           falkordb_spec: {:embedded, data_dir},
           construct_shared_clients: fn _spec ->
             %{llm_client: nil, embedder: nil, cross_encoder: nil}
           end,
           construct_instance: construct_instance,
           initialise_instance: fn _instance -> :ok end,
           warmup: false,
           embedded_falkordb_socket_timeout_ms: 60_000},
          id: :reflection_partial_graphiti
        )
      )

    assert {:error, {:python, "RuntimeError: lost after durable episode save"}} =
             GraphitiPool.add_episode(
               pool,
               "observations",
               content,
               "reflection:review",
               Gralkor.DefaultOntology,
               uuid: artefact_id,
               source_kind: :structured_record
             )

    assert {:error, :not_found} =
             GraphitiPool.get_episode(pool, "observations", artefact_id)

    assert {:error, :not_found} =
             Gralkor.Destination.Storage.Graphiti.get_artefact(
               Enum.find(reflection.outputs, &(&1.kind == :destination)),
               reflection.name,
               "operator-one",
               artefact_id
             )

    Application.put_env(
      :jido_gralkor,
      :destination_storage,
      Gralkor.Destination.Storage.Graphiti
    )

    assert {:ok, [%{destination: "observations", episodes: []}]} =
             Client.search(%Search{
               operator_id: "operator-one",
               query: "stored",
               destinations: ["observations"]
             })

    assert :ok =
             Gralkor.Destination.Storage.Graphiti.put_artefact(
               Enum.find(reflection.outputs, &(&1.kind == :destination)),
               reflection.name,
               "operator-one",
               partial_artefact
             )

    expected = Map.from_struct(partial_artefact)

    assert {:ok, [%{destination: "observations", episodes: [%{artefact: ^expected}]}]} =
             Client.search(%Search{
               operator_id: "operator-one",
               query: "stored",
               destinations: ["observations"]
             })

    assert :ok =
             GraphitiPool.add_episode(
               pool,
               "observations",
               content,
               "reflection:review",
               Gralkor.DefaultOntology,
               uuid: artefact_id,
               source_kind: :structured_record
             )

    assert {:ok,
            %{
              "content" => ^content,
              "uuid" => ^artefact_id,
              "extraction_complete" => true
            }} = GraphitiPool.get_episode(pool, "observations", artefact_id)

    graphiti = GraphitiPool.for(pool, "observations")

    {proof, _} =
      Pythonx.eval(
        """
        import asyncio
        async def proof():
            uid = artefact_id.decode('utf-8') if isinstance(artefact_id, (bytes, bytearray)) else artefact_id
            records, _, _ = await graphiti.driver.execute_query(
                "MATCH (e:Episodic {uuid: $uuid}) RETURN e._gralkor_extraction_complete AS complete",
                uuid=uid,
            )
            return [graphiti.extractions, records[0]['complete']]
        asyncio._gralkor_run(proof())
        """,
        %{"graphiti" => graphiti, "artefact_id" => artefact_id}
      )

    assert Pythonx.decode(proof) == [2, true]

    :ok
  end

  defp assert_upgrade_partial_contract do
    {pool, graphiti} = start_preclaim_graphiti_pool(:reflection_upgrade_partial_graphiti)
    reflection = hd(Application.fetch_env!(:jido_gralkor, :reflections))
    output = Enum.find(reflection.outputs, &(&1.kind == :destination))
    artefact_id = Artefact.id_for("operator-one", "ingestion-partial", "review")
    artefact = Artefact.new(artefact_id, %{"summary" => "stored"})
    content = Jason.encode!(Map.from_struct(artefact))

    seed_unmarked_reflection_episode(graphiti, artefact_id, content, "text")

    Pythonx.eval(
      """
      import asyncio
      uid = uuid.decode('utf-8') if isinstance(uuid, (bytes, bytearray)) else uuid
      asyncio._gralkor_run(graphiti.driver.execute_query(
          '''
          MATCH (episode:Episodic {uuid: $uuid})
          CREATE (entity:Entity {uuid: $entity, name: 'partial', group_id: episode.group_id})
          CREATE (episode)-[:MENTIONS {uuid: $mention, group_id: episode.group_id}]->(entity)
          RETURN entity.uuid AS uuid
          ''',
          uuid=uid,
          entity=f'{uid}-partial-entity',
          mention=f'{uid}-partial-mention',
      ))
      """,
      %{"graphiti" => graphiti, "uuid" => artefact_id}
    )

    assert {:ok, %{"extraction_complete" => false}} =
             GraphitiPool.get_episode(pool, "observations", artefact_id)

    assert {:error, {:incomplete_artefact, ^artefact}} =
             Gralkor.Destination.Storage.Graphiti.get_artefact(
               output,
               reflection.name,
               "operator-one",
               artefact_id
             )

    Application.put_env(
      :jido_gralkor,
      :destination_storage,
      Gralkor.Destination.Storage.Graphiti
    )

    assert {:ok, [%{destination: "observations", episodes: []}]} =
             Client.search(%Search{
               operator_id: "operator-one",
               query: "stored",
               destinations: ["observations"]
             })

    assert unmarked_episode?(graphiti, artefact_id)

    :ok
  end

  defp seed_unmarked_reflection_episode(graphiti, artefact_id, content, source) do
    Pythonx.eval(
      """
      import asyncio
      from datetime import datetime, timezone
      now = datetime.now(timezone.utc)
      group_id = group_id.decode('utf-8') if isinstance(group_id, (bytes, bytearray)) else group_id
      uid = uuid.decode('utf-8') if isinstance(uuid, (bytes, bytearray)) else uuid
      body = content.decode('utf-8') if isinstance(content, (bytes, bytearray)) else content
      episode_source = source.decode('utf-8') if isinstance(source, (bytes, bytearray)) else source
      asyncio._gralkor_run(graphiti.driver.execute_query(
          '''
          CREATE (episode:Episodic {
            uuid: $uuid,
            name: 'unmarked deterministic episode',
            group_id: $group_id,
            source: $source,
            source_description: 'reflection:review',
            content: $content,
            entity_edges: [],
            created_at: $created_at,
            valid_at: $valid_at
          })
          RETURN episode.uuid AS uuid
          ''',
          uuid=uid,
          content=body,
          source=episode_source,
          created_at=now,
          valid_at=now,
          group_id=group_id,
      ))
      """,
      %{
        "graphiti" => graphiti,
        "uuid" => artefact_id,
        "content" => content,
        "source" => source,
        "group_id" => Client.sanitize_group_id("observations")
      }
    )

    assert unmarked_episode?(graphiti, artefact_id)
  end

  defp unmarked_episode?(graphiti, artefact_id) do
    {unmarked, _} =
      Pythonx.eval(
        """
        import asyncio
        uid = uuid.decode('utf-8') if isinstance(uuid, (bytes, bytearray)) else uuid
        records, _, _ = asyncio._gralkor_run(graphiti.driver.execute_query(
            '''
            MATCH (episode:Episodic {uuid: $uuid})
            RETURN NOT '_gralkor_extraction_complete' IN keys(episode) AS unmarked
            ''',
            uuid=uid,
        ))
        records[0]['unmarked']
        """,
        %{"graphiti" => graphiti, "uuid" => artefact_id}
      )

    Pythonx.decode(unmarked)
  end

  defp assert_preclaim_incomplete_contract(source) do
    {pool, graphiti} = start_preclaim_graphiti_pool(:reflection_preclaim_incomplete_graphiti)
    reflection = hd(Application.fetch_env!(:jido_gralkor, :reflections))
    artefact_id = Artefact.id_for("operator-one", "ingestion-one", "review")
    artefact = Artefact.new(artefact_id, %{"summary" => "stored"})
    content = Jason.encode!(Map.from_struct(artefact))

    seed_unmarked_reflection_episode(graphiti, artefact_id, content, source)

    assert {:error, {:episode_conflict, ^artefact_id}} =
             GraphitiPool.add_episode(
               pool,
               "observations",
               "conflicting",
               "reflection:review",
               nil,
               uuid: artefact_id,
               source_kind:
                 Map.fetch!(%{"json" => :structured_record, "text" => :document}, source)
             )

    assert {:error, {:incomplete_artefact, ^artefact}} =
             Gralkor.Destination.Storage.Graphiti.get_artefact(
               Enum.find(reflection.outputs, &(&1.kind == :destination)),
               reflection.name,
               "operator-one",
               artefact_id
             )

    Application.put_env(
      :jido_gralkor,
      :destination_storage,
      Gralkor.Destination.Storage.Graphiti
    )

    assert {:ok, [%{destination: "observations", episodes: []}]} =
             Client.search(%Search{
               operator_id: "operator-one",
               query: "stored",
               destinations: ["observations"]
             })

    {released_claim, _} =
      Pythonx.eval(
        """
        import asyncio
        uid = uuid.decode('utf-8') if isinstance(uuid, (bytes, bytearray)) else uuid
        records, _, _ = asyncio._gralkor_run(graphiti.driver.execute_query(
            '''
            MATCH (claim:_GralkorEpisodeClaim {uuid: $uuid})
            RETURN claim.content AS content,
                   claim.owner AS owner,
                   claim.lease_until_ms AS lease_until_ms
            ''',
            uuid=uid,
        ))
        records[0]
        """,
        %{"graphiti" => graphiti, "uuid" => artefact_id}
      )

    assert Pythonx.decode(released_claim) == %{
             "content" => content,
             "lease_until_ms" => nil,
             "owner" => nil
           }

    assert :ok =
             Gralkor.Destination.Storage.Graphiti.put_artefact(
               Enum.find(reflection.outputs, &(&1.kind == :destination)),
               reflection.name,
               "operator-one",
               artefact
             )

    expected = Map.from_struct(artefact)

    assert {:ok, [%{destination: "observations", episodes: [%{artefact: ^expected}]}]} =
             Client.search(%Search{
               operator_id: "operator-one",
               query: "stored",
               destinations: ["observations"]
             })

    {proof, _} =
      Pythonx.eval(
        """
        import asyncio
        uid = uuid.decode('utf-8') if isinstance(uuid, (bytes, bytearray)) else uuid
        records, _, _ = asyncio._gralkor_run(graphiti.driver.execute_query(
            '''
            MATCH (episode:Episodic {uuid: $uuid})
            MATCH (claim:_GralkorEpisodeClaim {uuid: $uuid})
            RETURN episode.content AS episode_content,
                   episode.source AS episode_source,
                   episode._gralkor_extraction_complete AS complete,
                   claim.content AS claim_content
            ''',
            uuid=uid,
        ))
        [records[0], graphiti.extractions]
        """,
        %{"graphiti" => graphiti, "uuid" => artefact_id}
      )

    assert Pythonx.decode(proof) == [
             %{
               "claim_content" => content,
               "complete" => true,
               "episode_content" => content,
               "episode_source" => source
             },
             1
           ]

    :ok
  end

  defp start_preclaim_graphiti_pool(child_id) do
    start_embedded_graphiti_pool(child_id, """
    class PreclaimGraphitiContract:
        def __init__(self):
            self.driver = FalkorDriver(falkor_db=database, database=gid)
            self.extractions = 0

        async def add_episode(self, **kwargs):
            from graphiti_core.nodes import EpisodicNode
            self.extractions += 1
            episode = await EpisodicNode.get_by_uuid(self.driver, kwargs['uuid'])
            await episode.save(self.driver)
            from graphiti_core.graphiti import AddEpisodeResults
            return AddEpisodeResults(episode=episode, episodic_edges=[], nodes=[], edges=[], communities=[], community_edges=[])

        async def search_(self, query, config=None, group_ids=None, search_filter=None):
            from graphiti_core.nodes import EpisodicNode
            from graphiti_core.search.search_config import SearchResults
            episodes = await EpisodicNode.get_by_group_ids(
                self.driver,
                [gid] if group_ids is None else list(group_ids),
                limit=config.limit if config is not None else None,
            )
            return SearchResults(episodes=episodes)

    PreclaimGraphitiContract()
    """)
  end

  defp assert_shared_graph_claim_contract do
    data_dir =
      Path.join(
        System.tmp_dir!(),
        "reflection-shared-claims-#{Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)}"
      )

    File.mkdir_p!(data_dir)
    on_exit(fn -> File.rm_rf!(data_dir) end)
    start_supervised!(Gralkor.Python)

    construct_instance = fn database, _shared, group_id ->
      {graphiti, _} =
        Pythonx.eval(
          """
          import asyncio
          from graphiti_core.driver.falkordb_driver import FalkorDriver

          gid = group_id.decode('utf-8') if isinstance(group_id, (bytes, bytearray)) else group_id

          class ClaimAdmissionRecordingDriver(FalkorDriver):
              async def execute_query(self, cypher_query_, **kwargs):
                  if 'MERGE (c:_GralkorEpisodeClaim' in cypher_query_:
                      constraints = await self._get_graph(self._database).list_constraints()
                      self.claim_admissions.append(any(
                          constraint.get('type') == 'UNIQUE'
                          and constraint.get('label') == '_GralkorEpisodeClaim'
                          and constraint.get('properties') == ['uuid']
                          and str(constraint.get('status')).upper() == 'OPERATIONAL'
                          for constraint in constraints
                      ))
                  return await super().execute_query(cypher_query_, **kwargs)

          class SharedClaimGraphitiContract:
              def __init__(self):
                  self.driver = ClaimAdmissionRecordingDriver(falkor_db=database, database=gid)
                  self.driver.claim_admissions = []
                  self.extractions = 0
                  self.wait_for_replacement_owner = False
                  self.long_extraction_started = False
                  self.release_long_extraction = asyncio.Event()

              async def add_episode(self, **kwargs):
                  from datetime import datetime, timezone
                  from graphiti_core.edges import EntityEdge, EpisodicEdge
                  from graphiti_core.graphiti import add_nodes_and_edges_bulk
                  from graphiti_core.nodes import EntityNode, EpisodicNode
                  self.extractions += 1

                  if kwargs['uuid'] == 'embedded-renewed-claim':
                      self.long_extraction_started = True
                      await self.release_long_extraction.wait()

                  if kwargs['uuid'] == 'embedded-marker-fenced':
                      episode = await EpisodicNode.get_by_uuid(self.driver, kwargs['uuid'])
                      await episode.save(self.driver)
                      await self.driver.execute_query(
                          '''
                          CREATE (entity:Entity {uuid: 'embedded-marker-fenced-entity', group_id: $group_id})
                          RETURN entity.uuid AS uuid
                          ''',
                          group_id=gid,
                      )
                      await self.driver.execute_query(
                          '''
                          MATCH (c:_GralkorEpisodeClaim {uuid: $uuid})
                          SET c.owner = 'replacement-owner', c.generation = c.generation + 1
                          RETURN c.generation AS generation
                          ''',
                          uuid=kwargs['uuid'],
                      )
                      from graphiti_core.graphiti import AddEpisodeResults
                      return AddEpisodeResults(episode=episode, episodic_edges=[], nodes=[], edges=[], communities=[], community_edges=[])

                  if (
                      kwargs['uuid'] == 'embedded-stolen-claim'
                      and self.wait_for_replacement_owner
                  ):
                      self.wait_for_replacement_owner = False
                      for _ in range(1000):
                          records, _, _ = await self.driver.execute_query(
                              '''
                              MATCH (c:_GralkorEpisodeClaim {uuid: $uuid})
                              RETURN c.owner AS owner
                              ''',
                              uuid=kwargs['uuid'],
                          )
                          if records and records[0]['owner'] == 'replacement-owner':
                              break
                          await asyncio.sleep(0.01)
                      else:
                          raise RuntimeError('timed out waiting for replacement owner')
                  else:
                      await asyncio.sleep(0.1)

                  episode = await EpisodicNode.get_by_uuid(self.driver, kwargs['uuid'])

                  if kwargs['uuid'] in {'embedded-bulk-stolen', 'embedded-bulk-created'}:
                      suffix = kwargs['uuid'].removeprefix('embedded-bulk-')
                      now = datetime.now(timezone.utc)
                      left = EntityNode(
                          uuid=f'embedded-bulk-{suffix}-left',
                          name='left',
                          group_id=gid,
                          labels=['Person'],
                          created_at=now,
                          name_embedding=[0.1],
                      )
                      right = EntityNode(
                          uuid=f'embedded-bulk-{suffix}-right',
                          name='right',
                          group_id=gid,
                          labels=['Person', 'TeamMember'],
                          created_at=now,
                          name_embedding=[0.2],
                      )
                      mention = EpisodicEdge(
                          uuid=f'embedded-bulk-{suffix}-mention',
                          group_id=gid,
                          source_node_uuid=episode.uuid,
                          target_node_uuid=left.uuid,
                          created_at=now,
                      )
                      relation = EntityEdge(
                          uuid=f'embedded-bulk-{suffix}-relation',
                          group_id=gid,
                          source_node_uuid=left.uuid,
                          target_node_uuid=right.uuid,
                          created_at=now,
                          name='KNOWS',
                          fact='left knows right',
                          fact_embedding=[0.3],
                          episodes=[episode.uuid],
                      )
                      await episode.save(self.driver)
                      if suffix == 'stolen':
                          await self.driver.execute_query(
                              '''
                              MATCH (c:_GralkorEpisodeClaim {uuid: $uuid})
                              SET c.owner = 'replacement-owner', c.generation = c.generation + 1
                              RETURN c.generation AS generation
                              ''',
                              uuid=episode.uuid,
                          )
                      await add_nodes_and_edges_bulk(
                          self.driver,
                          [episode],
                          [mention],
                          [left, right],
                          [relation],
                          None,
                      )
                      from graphiti_core.graphiti import AddEpisodeResults
                      return AddEpisodeResults(episode=episode, episodic_edges=[mention], nodes=[left, right], edges=[relation], communities=[], community_edges=[])

                  await episode.save(self.driver)
                  await add_nodes_and_edges_bulk(
                      self.driver,
                      [episode],
                      [],
                      [],
                      [],
                      None,
                  )
                  from graphiti_core.graphiti import AddEpisodeResults
                  return AddEpisodeResults(episode=episode, episodic_edges=[], nodes=[], edges=[], communities=[], community_edges=[])

          SharedClaimGraphitiContract()
          """,
          %{"database" => database, "group_id" => group_id}
        )

      graphiti
    end

    common_options = [
      construct_shared_clients: fn _spec ->
        %{llm_client: nil, embedder: nil, cross_encoder: nil}
      end,
      construct_instance: construct_instance,
      initialise_instance: fn _instance -> :ok end,
      warmup: false,
      embedded_falkordb_socket_timeout_ms: 60_000
    ]

    first_pool =
      start_supervised!(
        Supervisor.child_spec(
          {GraphitiPool,
           [
             name: nil,
             table: :"shared_claims_first_#{System.unique_integer([:positive])}",
             falkordb_spec: {:embedded, data_dir}
           ] ++ common_options},
          id: :reflection_shared_claims_first
        )
      )

    database = :sys.get_state(first_pool).falkor_db

    second_pool =
      start_supervised!(
        Supervisor.child_spec(
          {GraphitiPool,
           [
             name: nil,
             table: :"shared_claims_second_#{System.unique_integer([:positive])}",
             falkordb_spec: {:remote, []},
             construct_falkor_db: fn _spec -> database end,
             close_falkor_db: fn _database -> :ok end
           ] ++ common_options},
          id: :reflection_shared_claims_second
        )
      )

    first_graph = GraphitiPool.for(first_pool, "observations")
    second_graph = GraphitiPool.for(second_pool, "observations")
    graph_group_id = Client.sanitize_group_id("observations")

    Pythonx.eval(
      "first_graph.wait_for_replacement_owner = True",
      %{"first_graph" => first_graph}
    )

    equal_writes = [
      Task.async(fn ->
        GraphitiPool.add_episode(first_pool, "observations", "same", "source", nil,
          uuid: "embedded-shared-equal"
        )
      end),
      Task.async(fn ->
        GraphitiPool.add_episode(second_pool, "observations", "same", "source", nil,
          uuid: "embedded-shared-equal",
          source_kind: :structured_record
        )
      end)
    ]

    assert [:ok, :ok] = Task.await_many(equal_writes, 30_000)

    {equal_extractions, _} =
      Pythonx.eval(
        "first.extractions + second.extractions",
        %{"first" => first_graph, "second" => second_graph}
      )

    assert Pythonx.decode(equal_extractions) == 1

    conflicting_writes = [
      Task.async(fn ->
        GraphitiPool.add_episode(first_pool, "observations", "first", "source", nil,
          uuid: "embedded-shared-conflict"
        )
      end),
      Task.async(fn ->
        GraphitiPool.add_episode(second_pool, "observations", "second", "source", nil,
          uuid: "embedded-shared-conflict"
        )
      end)
    ]

    conflict_outcomes = Task.await_many(conflicting_writes, 30_000)
    assert Enum.count(conflict_outcomes, &(&1 == :ok)) == 1

    assert Enum.count(
             conflict_outcomes,
             &(&1 == {:error, {:episode_conflict, "embedded-shared-conflict"}})
           ) == 1

    stale_write =
      Task.async(fn ->
        GraphitiPool.add_episode(first_pool, "observations", "same", "source", nil,
          uuid: "embedded-stolen-claim"
        )
      end)

    assert eventually(fn -> graph_claim_exists?(first_graph, "embedded-stolen-claim") end)

    Pythonx.eval(
      """
      import asyncio
      asyncio._gralkor_run(graph.driver.execute_query(
          '''
          MATCH (c:_GralkorEpisodeClaim {uuid: $uuid})
          SET c.owner = 'replacement-owner', c.generation = c.generation + 1
          RETURN c.generation AS generation
          ''',
          uuid='embedded-stolen-claim',
      ))
      """,
      %{"graph" => first_graph}
    )

    assert {:error, {:python, stale_error}} = Task.await(stale_write, 30_000)
    assert Regex.match?(~r/episode claim(?: renewal)? lost/, stale_error)

    assert {:error, :not_found} =
             GraphitiPool.get_episode(first_pool, "observations", "embedded-stolen-claim")

    bulk_stale_write =
      Task.async(fn ->
        GraphitiPool.add_episode(first_pool, "observations", "same", "source", nil,
          uuid: "embedded-bulk-stolen"
        )
      end)

    assert {:error, {:python, bulk_stale_error}} = Task.await(bulk_stale_write, 30_000)
    assert Regex.match?(~r/episode claim(?: renewal)? lost/, bulk_stale_error)

    {bulk_stale_proof, _} =
      Pythonx.eval(
        """
        import asyncio
        async def bulk_stale_proof():
            records, _, _ = await graph.driver.execute_query(
                '''
                OPTIONAL MATCH (episode:Episodic {uuid: 'embedded-bulk-stolen'})
                OPTIONAL MATCH (left:Entity {uuid: 'embedded-bulk-stolen-left'})
                OPTIONAL MATCH (right:Entity {uuid: 'embedded-bulk-stolen-right'})
                OPTIONAL MATCH ()-[mention:MENTIONS {uuid: 'embedded-bulk-stolen-mention'}]->()
                OPTIONAL MATCH ()-[relation:RELATES_TO {uuid: 'embedded-bulk-stolen-relation'}]->()
                RETURN episode IS NOT NULL AS episode,
                       left IS NOT NULL AS left,
                       right IS NOT NULL AS right,
                       mention IS NOT NULL AS mention,
                       relation IS NOT NULL AS relation
                '''
            )
            return records[0]
        asyncio._gralkor_run(bulk_stale_proof())
        """,
        %{"graph" => first_graph}
      )

    assert Pythonx.decode(bulk_stale_proof) == %{
             "episode" => false,
             "left" => false,
             "mention" => false,
             "relation" => false,
             "right" => false
           }

    assert :ok =
             GraphitiPool.add_episode(
               first_pool,
               "observations",
               "same",
               "source",
               nil,
               uuid: "embedded-bulk-created"
             )

    {bulk_created_proof, _} =
      Pythonx.eval(
        """
        import asyncio
        async def bulk_created_proof():
            records, _, _ = await graph.driver.execute_query(
                '''
                MATCH (episode:Episodic {uuid: 'embedded-bulk-created'})
                MATCH (left:Entity {uuid: 'embedded-bulk-created-left'})
                MATCH (right:Entity {uuid: 'embedded-bulk-created-right'})
                MATCH (episode)-[mention:MENTIONS {uuid: 'embedded-bulk-created-mention'}]->(left)
                MATCH (left)-[relation:RELATES_TO {uuid: 'embedded-bulk-created-relation'}]->(right)
                RETURN episode._gralkor_extraction_complete AS complete,
                       mention.uuid AS mention,
                       relation.uuid AS relation,
                       labels(left) AS left_labels,
                       left.labels AS left_labels_property,
                       labels(right) AS right_labels,
                       right.labels AS right_labels_property
                '''
            )
            return records[0]
        asyncio._gralkor_run(bulk_created_proof())
        """,
        %{"graph" => first_graph}
      )

    assert %{
             "complete" => true,
             "mention" => "embedded-bulk-created-mention",
             "relation" => "embedded-bulk-created-relation",
             "left_labels" => left_labels,
             "left_labels_property" => nil,
             "right_labels" => right_labels,
             "right_labels_property" => nil
           } = Pythonx.decode(bulk_created_proof)

    assert Enum.sort(left_labels) == ["Entity", "Person"]
    assert Enum.sort(right_labels) == ["Entity", "Person", "TeamMember"]

    Pythonx.eval(
      """
      import asyncio
      asyncio._gralkor_run(graph.driver.execute_query(
          '''
          MATCH (c:_GralkorEpisodeClaim {uuid: $uuid})
          SET c.owner = NULL, c.lease_until_ms = 0
          RETURN c.generation AS generation
          ''',
          uuid='embedded-stolen-claim',
      ))
      """,
      %{"graph" => first_graph}
    )

    assert :ok =
             GraphitiPool.add_episode(
               second_pool,
               "observations",
               "same",
               "source",
               nil,
               uuid: "embedded-stolen-claim"
             )

    assert {:ok, %{"extraction_complete" => true}} =
             GraphitiPool.get_episode(
               first_pool,
               "observations",
               "embedded-stolen-claim"
             )

    assert_completion_marker_fenced(first_pool, first_graph, graph_group_id)
    assert_graph_server_time_expiry(first_pool, first_graph, graph_group_id)
    assert_claim_uniqueness_constraint(first_graph, second_graph)
    assert_lease_renewal(first_pool, second_pool, first_graph, second_graph)

    :ok
  end

  defp assert_lease_renewal(first_pool, second_pool, first_graph, second_graph) do
    set_claim_lease_ms([first_graph, second_graph], 300)
    extractions_before = extraction_count(first_graph, second_graph)

    owner_write =
      Task.async(fn ->
        GraphitiPool.add_episode(first_pool, "observations", "same", "source", nil,
          uuid: "embedded-renewed-claim"
        )
      end)

    assert eventually(fn -> python_flag?(first_graph, "long_extraction_started") end)
    acquired = server_lease(first_graph, "embedded-renewed-claim")

    contender_write =
      Task.async(fn ->
        GraphitiPool.add_episode(second_pool, "observations", "same", "source", nil,
          uuid: "embedded-renewed-claim"
        )
      end)

    Process.sleep(1_200)
    renewed = server_lease(first_graph, "embedded-renewed-claim")

    assert renewed["owner"] == acquired["owner"]
    assert renewed["generation"] == acquired["generation"]
    assert renewed["lease_until_ms"] > acquired["lease_until_ms"]
    assert renewed["lease_until_ms"] > renewed["now_ms"]
    assert Task.yield(contender_write, 0) == nil
    refute python_flag?(second_graph, "long_extraction_started")

    Pythonx.eval(
      "import asyncio\nasyncio._gralkor_loop.call_soon_threadsafe(graph.release_long_extraction.set)",
      %{"graph" => first_graph}
    )

    assert :ok = Task.await(owner_write, 30_000)
    assert :ok = Task.await(contender_write, 30_000)
    assert extraction_count(first_graph, second_graph) == extractions_before + 1

    assert server_lease(first_graph, "embedded-renewed-claim")["generation"] ==
             acquired["generation"]

    set_claim_lease_ms([first_graph, second_graph], 30_000)
  end

  defp set_claim_lease_ms(graphs, lease_ms) do
    Enum.each(graphs, fn graph ->
      Pythonx.eval("graph._gralkor_claim_lease_ms = lease_ms", %{
        "graph" => graph,
        "lease_ms" => lease_ms
      })
    end)
  end

  defp extraction_count(first_graph, second_graph) do
    {count, _} =
      Pythonx.eval(
        "first.extractions + second.extractions",
        %{"first" => first_graph, "second" => second_graph}
      )

    Pythonx.decode(count)
  end

  defp server_lease(graph, uuid) do
    {lease, _} =
      Pythonx.eval(
        """
        import asyncio
        uid = uuid.decode('utf-8') if isinstance(uuid, (bytes, bytearray)) else uuid
        records, _, _ = asyncio._gralkor_run(graph.driver.execute_query(
            '''
            MATCH (c:_GralkorEpisodeClaim {uuid: $uuid})
            RETURN c.owner AS owner,
                   c.generation AS generation,
                   c.lease_until_ms AS lease_until_ms,
                   timestamp() AS now_ms
            ''',
            uuid=uid,
        ))
        records[0]
        """,
        %{"graph" => graph, "uuid" => uuid}
      )

    Pythonx.decode(lease)
  end

  defp python_flag?(graph, attribute) do
    {value, _} =
      Pythonx.eval(
        "bool(getattr(graph, attribute.decode('utf-8')))",
        %{"graph" => graph, "attribute" => attribute}
      )

    Pythonx.decode(value)
  end

  defp assert_completion_marker_fenced(pool, graph, graph_group_id) do
    Pythonx.eval(
      """
      import asyncio
      from datetime import datetime, timezone
      now = datetime.now(timezone.utc)
      group_id = group_id.decode('utf-8') if isinstance(group_id, (bytes, bytearray)) else group_id
      asyncio._gralkor_run(graph.driver.execute_query(
          '''
          CREATE (episode:Episodic {
            uuid: 'embedded-marker-fenced',
            name: 'committed graph effects',
            group_id: $group_id,
            source: 'text',
            source_description: 'source',
            content: 'same',
            entity_edges: [],
            created_at: $now,
            valid_at: $now
          })
          RETURN episode.uuid AS uuid
          ''',
          group_id=group_id,
          now=now,
      ))
      """,
      %{"graph" => graph, "group_id" => graph_group_id}
    )

    assert {:error, {:python, marker_error}} =
             GraphitiPool.add_episode(pool, "observations", "same", "source", nil,
               uuid: "embedded-marker-fenced"
             )

    assert marker_error =~ "episode claim lost before completion"

    assert {:ok, %{"extraction_complete" => false}} =
             GraphitiPool.get_episode(pool, "observations", "embedded-marker-fenced")

    {marker_proof, _} =
      Pythonx.eval(
        """
        import asyncio
        records, _, _ = asyncio._gralkor_run(graph.driver.execute_query(
            '''
            MATCH (episode:Episodic {uuid: 'embedded-marker-fenced'})
            MATCH (entity:Entity {uuid: 'embedded-marker-fenced-entity'})
            MATCH (claim:_GralkorEpisodeClaim {uuid: 'embedded-marker-fenced'})
            RETURN episode._gralkor_extraction_complete AS complete,
                   claim.owner AS owner
            '''
        ))
        records[0]
        """,
        %{"graph" => graph}
      )

    assert Pythonx.decode(marker_proof) == %{"complete" => nil, "owner" => "replacement-owner"}
  end

  defp assert_graph_server_time_expiry(pool, graph, graph_group_id) do
    seed_server_lease(graph, graph_group_id, "embedded-server-expired", "expired-owner", -1)

    with_python_clock_offset(-1_000_000, fn ->
      assert :ok =
               GraphitiPool.add_episode(pool, "observations", "same", "source", nil,
                 uuid: "embedded-server-expired"
               )
    end)

    assert server_claim(graph, "embedded-server-expired")["generation"] == 8

    seed_server_lease(graph, graph_group_id, "embedded-server-live", "live-owner", 1_500)

    with_python_clock_offset(1_000_000, fn ->
      live_write =
        Task.async(fn ->
          GraphitiPool.add_episode(pool, "observations", "same", "source", nil,
            uuid: "embedded-server-live"
          )
        end)

      Process.sleep(500)

      assert %{"owner" => "live-owner", "generation" => 7} =
               server_claim(graph, "embedded-server-live")

      assert :ok = Task.await(live_write, 30_000)
    end)

    assert server_claim(graph, "embedded-server-live")["generation"] == 8
  end

  defp seed_server_lease(graph, graph_group_id, uuid, owner, lease_offset_ms) do
    Pythonx.eval(
      """
      import asyncio
      group_id = group_id.decode('utf-8') if isinstance(group_id, (bytes, bytearray)) else group_id
      uid = uuid.decode('utf-8') if isinstance(uuid, (bytes, bytearray)) else uuid
      holder = owner.decode('utf-8') if isinstance(owner, (bytes, bytearray)) else owner
      asyncio._gralkor_run(graph.driver.execute_query(
          '''
          MERGE (c:_GralkorEpisodeClaim {uuid: $uuid})
          ON CREATE SET
            c.group_id = $group_id,
            c.content = 'same',
            c.source = 'text',
            c.source_description = 'source',
            c.owner = $owner,
            c.generation = 7,
            c.lease_until_ms = timestamp() + $lease_offset_ms
          RETURN c.generation AS generation
          ''',
          uuid=uid,
          group_id=group_id,
          owner=holder,
          lease_offset_ms=lease_offset_ms,
      ))
      """,
      %{
        "graph" => graph,
        "group_id" => graph_group_id,
        "uuid" => uuid,
        "owner" => owner,
        "lease_offset_ms" => lease_offset_ms
      }
    )
  end

  defp server_claim(graph, uuid) do
    {claim, _} =
      Pythonx.eval(
        """
        import asyncio
        uid = uuid.decode('utf-8') if isinstance(uuid, (bytes, bytearray)) else uuid
        records, _, _ = asyncio._gralkor_run(graph.driver.execute_query(
            'MATCH (c:_GralkorEpisodeClaim {uuid: $uuid}) RETURN c.owner AS owner, c.generation AS generation',
            uuid=uid,
        ))
        records[0]
        """,
        %{"graph" => graph, "uuid" => uuid}
      )

    Pythonx.decode(claim)
  end

  defp with_python_clock_offset(offset_seconds, operation) do
    Pythonx.eval(
      """
      import time
      if not hasattr(time, '_gralkor_test_real_time'):
          time._gralkor_test_real_time = time.time
      real_time = time._gralkor_test_real_time
      time.time = lambda: real_time() + offset_seconds
      None
      """,
      %{"offset_seconds" => offset_seconds}
    )

    try do
      operation.()
    after
      Pythonx.eval("import time\ntime.time = time._gralkor_test_real_time\nNone", %{})
    end
  end

  defp assert_claim_uniqueness_constraint(first_graph, second_graph) do
    {proof, _} =
      Pythonx.eval(
        """
        import asyncio
        async def constraint_proof():
            graph = first.driver._get_graph(first.driver._database)
            constraints = await graph.list_constraints()
            matching = [
                [constraint['type'], constraint['label'], constraint['properties'], str(constraint['status']).upper()]
                for constraint in constraints
                if constraint.get('label') == '_GralkorEpisodeClaim'
            ]
            try:
                await graph.query(
                    "CREATE (:_GralkorEpisodeClaim {uuid: 'embedded-shared-equal'})"
                )
                duplicate_rejected = False
            except Exception:
                duplicate_rejected = True
            return {
                'constraints': matching,
                'duplicate_rejected': duplicate_rejected,
                'admissions': first.driver.claim_admissions + second.driver.claim_admissions,
            }
        asyncio._gralkor_run(constraint_proof())
        """,
        %{"first" => first_graph, "second" => second_graph}
      )

    assert %{
             "constraints" => [["UNIQUE", "_GralkorEpisodeClaim", ["uuid"], "OPERATIONAL"]],
             "duplicate_rejected" => true,
             "admissions" => admissions
           } = Pythonx.decode(proof)

    assert admissions != []
    assert Enum.all?(admissions)
  end

  defp eventually(assertion, attempts \\ 100)

  defp eventually(assertion, attempts) when attempts > 0 do
    if assertion.() do
      true
    else
      Process.sleep(10)
      eventually(assertion, attempts - 1)
    end
  end

  defp eventually(_assertion, 0), do: false

  defp graph_claim_exists?(graph, uuid) do
    {exists, _} =
      Pythonx.eval(
        """
        import asyncio
        uid = uuid.decode('utf-8') if isinstance(uuid, (bytes, bytearray)) else uuid
        records, _, _ = asyncio._gralkor_run(graph.driver.execute_query(
            'MATCH (c:_GralkorEpisodeClaim {uuid: $uuid}) RETURN c.uuid AS uuid',
            uuid=uid,
        ))
        bool(records)
        """,
        %{"graph" => graph, "uuid" => uuid}
      )

    Pythonx.decode(exists)
  end

  defp assert_verified(key, verification, arguments \\ []) do
    cache_key = {__MODULE__, key}

    result =
      :global.trans(cache_key, fn ->
        case :persistent_term.get(cache_key, :missing) do
          :ok ->
            :ok

          :missing ->
            :ok = apply(verification, arguments)
            :persistent_term.put(cache_key, :ok)
            :ok
        end
      end)

    assert result == :ok
  end

  defp in_memory_artefact(reflection) do
    output = Enum.find(reflection.outputs, &(&1.kind == :destination))
    {output, Artefact.new("stable-id", %{"summary" => "stored"})}
  end

  defp put_in_memory(output, reflection, artefact) do
    Gralkor.Destination.Storage.InMemory.put_artefact(
      output,
      reflection.name,
      "operator-one",
      artefact
    )
  end

  defp get_in_memory(output, reflection, artefact_id) do
    Gralkor.Destination.Storage.InMemory.get_artefact(
      output,
      reflection.name,
      "operator-one",
      artefact_id
    )
  end

  defp in_memory_search(output, reflection) do
    {:ok, %{episodes: episodes}} =
      Gralkor.Destination.Storage.InMemory.search(
        output.destination,
        "operator-one",
        "",
        limits: Gralkor.Search.limits()
      )

    reflection_name = reflection.name
    for %{artefact: artefact, reflection: ^reflection_name} <- episodes, do: artefact
  end

  defp restore_env(key, nil), do: Application.delete_env(:jido_gralkor, key)
  defp restore_env(key, value), do: Application.put_env(:jido_gralkor, key, value)
end
