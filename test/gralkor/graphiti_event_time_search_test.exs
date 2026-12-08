defmodule Gralkor.GraphitiEventTimeSearchTest do
  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag timeout: 120_000

  alias Gralkor.GraphitiPool

  # Memory telling of times before and after 2026-06-01 (`BOUND`), with vectors
  # ever farther from the query vector [1, 0, 0] down each list. Thirty facts and
  # thirty episodes that tell only of 2026-01-01 lie nearer the query than any
  # other, so that they would fill a search's limit if they were admitted.
  @seeding """
  import math
  import random
  import graphiti_core.search.search as search_module
  import graphiti_core.search.search_utils as search_utils

  Filters = search_utils._gralkor_search_filters
  QUERY = [1.0, 0.0, 0.0]
  BOUND = '2026-06-01T00:00:00+00:00'
  OLD = '2026-01-01T00:00:00+00:00'
  AUGUST = '2026-08-01T00:00:00+00:00'
  RECENT = '2026-07-01T00:00:00+00:00'
  CREATED = '2026-11-01T00:00:00+00:00'
  ALPHA = ['lens:alpha']
  BETA = ['lens:beta']

  def at_cosine(cosine, seed):
      angle = random.Random(seed).uniform(0, 2 * math.pi)
      side = math.sqrt(max(0.0, 1 - cosine * cosine))
      return [cosine, side * math.cos(angle), side * math.sin(angle)]

  FACTS = [
      # uuid, valid_at, reference_time, created_at, writers, cosine
      ['true-recently', RECENT, RECENT, CREATED, ALPHA, 0.90],
      ['true-in-august', AUGUST, AUGUST, AUGUST, ALPHA, 0.89],
      ['told-recently', None, RECENT, CREATED, BETA, 0.88],
      ['created-recently', None, None, CREATED, ALPHA, 0.87],
      ['true-long-ago', OLD, RECENT, CREATED, ALPHA, 0.99],
      ['told-long-ago', None, OLD, CREATED, ALPHA, 0.99],
      ['created-long-ago', None, None, OLD, ALPHA, 0.99],
  ] + [['older-' + str(i), OLD, OLD, OLD, ALPHA, 0.98] for i in range(30)]

  EPISODES = [
      ['amber recent event', RECENT, CREATED, ALPHA],
      ['amber recent event in august', AUGUST, AUGUST, BETA],
      ['amber long ago event', OLD, CREATED, ALPHA],
  ] + [['amber amber amber older event ' + str(i), OLD, OLD, ALPHA] for i in range(30)]

  async def seed():
      await g.driver.execute_query(
          'UNWIND $rows AS r CREATE (n:Entity {uuid: r[0], name: r[0], group_id: $group, summary: r[0], '
          'created_at: r[1], _gralkor_writers: r[2]}) SET n.name_embedding = vecf32(r[3])',
          group='g',
          rows=[['new-entity', CREATED, ALPHA, at_cosine(0.9, 1)], ['old-entity', OLD, ALPHA, at_cosine(0.99, 2)]],
      )
      await g.driver.execute_query(
          'UNWIND $rows AS r MATCH (n:Entity {uuid: \\'new-entity\\'}) '
          'CREATE (n)-[e:RELATES_TO {uuid: r[0], name: \\'OWNS\\', fact: r[0], group_id: $group, episodes: [], '
          'created_at: r[3], _gralkor_writers: r[4]}]->(n) '
          'SET e.valid_at = r[1], e.reference_time = r[2], e.fact_embedding = vecf32(r[5])',
          group='g',
          rows=[row[:5] + [at_cosine(row[5], index)] for index, row in enumerate(FACTS)],
      )
      await g.driver.execute_query(
          'UNWIND $rows AS r CREATE (:Episodic {uuid: r[0], name: r[0], group_id: $group, source: \\'text\\', '
          'source_description: \\'notes\\', content: r[0], entity_edges: [], valid_at: r[1], created_at: r[2], '
          '_gralkor_writers: r[3]})',
          group='g',
          rows=EPISODES,
      )
  seed()
  """

  @searching """
  import graphiti_core.search.search as search_module
  import graphiti_core.search.search_utils as search_utils

  Filters = search_utils._gralkor_search_filters
  QUERY = [1.0, 0.0, 0.0]
  BOUND = '2026-06-01T00:00:00+00:00'

  async def recorded(call):
      sent = []
      original = g.driver.execute_query
      async def recording(cypher, **params):
          sent.append({'cypher': cypher, **{k: v for k, v in params.items() if k not in ('search_vector', 'routing_')}})
          return await original(cypher, **params)
      g.driver.execute_query = recording
      try:
          result = await call()
      finally:
          del g.driver.execute_query
      return result, sent

  async def facts(restriction, limit=10, wrapped=True):
      function = search_module.edge_similarity_search
      function = function if wrapped else function._gralkor_original
      found = await function(g.driver, QUERY, None, None, restriction, ['g'], limit, 0.5)
      return [record.uuid for record in found]

  async def entities(restriction, limit=10):
      found = await search_module.node_similarity_search(g.driver, QUERY, restriction, ['g'], limit, 0.5)
      return [record.uuid for record in found]

  async def episodes(restriction, limit=10):
      found = await search_module.episode_fulltext_search(g.driver, 'amber', restriction, ['g'], limit)
      return [record.content for record in found]
  """

  @recent_facts ["true-recently", "true-in-august", "told-recently", "created-recently"]

  setup_all do
    {:ok, _applications} = Application.ensure_all_started(:pythonx)
    :ok
  end

  describe "when a graph's indexes are built" do
    setup [:start_real_embedded_pool]

    test "then the reference times of its facts have a range index", %{pid: pid} do
      instance = GraphitiPool.for(pid, "events")
      assert "reference_time" in fact_index_properties(instance)
    end

    test "and building them again succeeds", %{pid: pid} do
      instance = GraphitiPool.for(pid, "events")
      assert :ok = GraphitiPool.initialise_instance(instance)
      assert "reference_time" in fact_index_properties(instance)
    end
  end

  describe "when a search runs with an earliest event time" do
    setup [:start_real_embedded_pool, :seed_with_vector_indexes]

    test "then a fact is admitted only when the time it became true, else its episode's reference time, else its creation time, is at or after it",
         %{instance: instance} do
      found = run(instance, "facts(Filters(happened_since=BOUND))")
      assert Enum.sort(found) == Enum.sort(@recent_facts)
    end

    test "and an entity is admitted only when it was created at or after it",
         %{instance: instance} do
      assert run(instance, "entities(Filters(happened_since=BOUND))") == ["new-entity"]
    end

    test "and an episode is admitted only when its reference time is at or after it",
         %{instance: instance} do
      found = run(instance, "episodes(Filters(happened_since=BOUND))")
      assert Enum.sort(found) == ["amber recent event", "amber recent event in august"]
    end

    test "and each admission is applied inside its query, before its limit",
         %{instance: instance} do
      assert run(instance, "facts(Filters(happened_since=BOUND), limit=2)") ==
               ["true-recently", "true-in-august"]

      assert run(instance, "entities(Filters(happened_since=BOUND), limit=1)") == ["new-entity"]

      assert length(run(instance, "episodes(Filters(happened_since=BOUND), limit=2)")) == 2
    end

    test "and an earliest creation time and included and excluded writers are applied in the same queries",
         %{instance: instance} do
      found =
        run(instance, """
        recorded(lambda: facts(Filters(
            happened_since=BOUND, since='2026-10-01T00:00:00Z', writers=['lens:*'], excluded_writers=['lens:beta'],
        )))
        """)

      {uuids, sent} = found
      assert Enum.sort(uuids) == ["created-recently", "true-recently"]

      queries = Enum.filter(sent, &(&1["cypher"] =~ "$gralkor_happened_since"))
      assert queries != []

      for query <- queries,
          clause <- ["$gralkor_since", "_gralkor_writers", "$gralkor_excluded_writers"] do
        assert query["cypher"] =~ clause
      end

      assert run(instance, "episodes(Filters(happened_since=BOUND, writers=['lens:beta']))") ==
               ["amber recent event in august"]
    end
  end

  describe "when a search runs with an earliest event time > while the graph's fact vector index is built" do
    setup [:start_real_embedded_pool, :seed_with_vector_indexes]

    test "then the earliest event time is applied to what the vector index gives, inside the same query",
         %{instance: instance} do
      {uuids, sent} =
        run(instance, "recorded(lambda: facts(Filters(happened_since=BOUND), limit=4))")

      assert Enum.sort(uuids) == Enum.sort(@recent_facts)
      [lookup] = Enum.filter(sent, &(&1["cypher"] =~ "db.idx.vector"))
      assert lookup["cypher"] =~ "$gralkor_happened_since"
      {clause, _} = :binary.match(lookup["cypher"], "$gralkor_happened_since")
      {limit, _} = :binary.match(lookup["cypher"], "LIMIT $limit")
      assert clause < limit
      refute Enum.any?(sent, &(&1["cypher"] =~ "vec.cosineDistance"))
    end
  end

  describe "when a search runs with an earliest event time > while the graph's fact vector index is not built" do
    setup [:start_real_embedded_pool, :seed_without_fact_vector_index]

    test "then the fact query returns the facts, in order, that the graph library's own query returns under the same restrictions",
         %{instance: instance} do
      [wrapped, own] =
        run(instance, """
        async def both():
            restriction = Filters(happened_since=BOUND, excluded_writers=['lens:beta'])
            return [await facts(restriction), await facts(restriction, wrapped=False)]
        both()
        """)

      assert wrapped == own
      assert wrapped == ["true-recently", "true-in-august", "created-recently"]
    end

    test "and the fact query finds its facts through the range indexes of their times before it reads any entity",
         %{instance: instance} do
      {_uuids, sent} = run(instance, "recorded(lambda: facts(Filters(happened_since=BOUND)))")

      [query] = Enum.filter(sent, &(&1["cypher"] =~ "$gralkor_happened_since"))
      cypher = query["cypher"]
      {clause, _} = :binary.match(cypher, "$gralkor_happened_since")
      {start_node, _} = :binary.match(cypher, "startNode(e)")
      assert clause < start_node

      plan = profile(instance, cypher, Map.put(query, "search_vector", [1.0, 0.0, 0.0]))
      refute plan =~ "All Node Scan"

      [_, read] = Regex.run(~r/Edge By Index Scan[^\n]*Records produced: (\d+)/, plan)
      assert String.to_integer(read) == 6
    end
  end

  defp start_real_embedded_pool(_context) do
    data_dir =
      Path.join(
        System.tmp_dir!(),
        "gralkor_event_time_#{Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)}"
      )

    on_exit(fn -> File.rm_rf!(data_dir) end)

    {embedder, _} =
      Pythonx.eval(
        """
        from graphiti_core.embedder.openai import OpenAIEmbedder, OpenAIEmbedderConfig
        OpenAIEmbedder(config=OpenAIEmbedderConfig(api_key='unused', base_url='http://127.0.0.1:1', embedding_dim=3))
        """,
        %{}
      )

    pid =
      start_supervised!(
        {GraphitiPool,
         name: nil,
         table: :"event_time_pool_#{System.unique_integer([:positive])}",
         falkordb_spec: {:embedded, data_dir},
         construct_shared_clients: fn _spec ->
           %{llm_client: nil, embedder: embedder, cross_encoder: nil}
         end,
         warmup: false,
         install_loop_fn: &Gralkor.Python.install_async_runtime/0}
      )

    %{pid: pid}
  end

  defp seed_with_vector_indexes(%{pid: pid}) do
    instance = GraphitiPool.for(pid, "events")
    Gralkor.Python.run_coroutine(@seeding, %{"g" => instance})
    assert eventually(fn -> indexes_operational?(instance) end)
    %{instance: instance}
  end

  defp seed_without_fact_vector_index(%{pid: pid}) do
    instance = GraphitiPool.for(pid, "events")
    graph_query(instance, "DROP VECTOR INDEX FOR ()-[e:RELATES_TO]-() ON (e.fact_embedding)")

    assert eventually(fn ->
             instance
             |> graph_query(fact_range_index_rows())
             |> Enum.all?(
               &(not Enum.any?(Map.values(&1["types"]), fn types -> "VECTOR" in types end))
             )
           end)

    Gralkor.Python.run_coroutine(@seeding, %{"g" => instance})
    assert eventually(fn -> indexes_operational?(instance) end)
    %{instance: instance}
  end

  defp run(instance, code) do
    (@searching <> code)
    |> Gralkor.Python.run_coroutine(%{"g" => instance})
    |> Pythonx.decode()
  end

  # Six facts carry a time at or after the bound in one of the three fields;
  # the other thirty-one carry none, and the index scan reads only the six.
  defp profile(instance, cypher, params) do
    """
    def text(value):
        if isinstance(value, (bytes, bytearray)):
            return value.decode('utf-8')
        if isinstance(value, list):
            return [text(item) for item in value]
        return value
    async def profiled():
        graph = g.driver.client.select_graph(g.driver._database)
        arguments = {text(key): text(value) for key, value in params.items() if text(key) != 'cypher'}
        plan = await graph.profile(text(cypher), arguments)
        return "\\n".join(plan.plan)
    profiled()
    """
    |> Gralkor.Python.run_coroutine(%{"g" => instance, "cypher" => cypher, "params" => params})
    |> Pythonx.decode()
  end

  defp fact_range_index_rows do
    "CALL db.indexes() YIELD label, entitytype, properties, types, status " <>
      "WHERE label = 'RELATES_TO' AND entitytype = 'RELATIONSHIP' RETURN properties, types, status"
  end

  defp fact_index_properties(instance) do
    instance |> graph_query(fact_range_index_rows()) |> Enum.flat_map(& &1["properties"])
  end

  defp indexes_operational?(instance) do
    instance
    |> graph_query("CALL db.indexes() YIELD status RETURN status")
    |> Enum.all?(&(&1["status"] == "OPERATIONAL"))
  end

  defp graph_query(instance, query) do
    {records, _header, _summary} =
      "g.driver.execute_query(query.decode('utf-8'))"
      |> Gralkor.Python.run_coroutine(%{"g" => instance, "query" => query})
      |> Pythonx.decode()

    records
  end

  defp eventually(assertion, attempts \\ 300)
  defp eventually(_assertion, 0), do: false

  defp eventually(assertion, attempts) do
    if assertion.() do
      true
    else
      Process.sleep(10)
      eventually(assertion, attempts - 1)
    end
  end
end
