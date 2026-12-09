defmodule Gralkor.GraphitiEventTimeSearchTest do
  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag timeout: 120_000

  alias Gralkor.GraphitiPool

  # Memory telling of times before and after 2026-06-01 (`BOUND`), with vectors
  # ever farther from the query vector [1, 0, 0] down each list. Thirty facts and
  # thirty episodes that tell only of 2026-01-01 lie nearer the query than any
  # other, so that they would fill a search's limit if they were admitted. One
  # fact, created on 2026-05-01 (`EARLY`), tells of August; five entities were
  # created on 2026-01-01.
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
  EARLY = '2026-05-01T00:00:00+00:00'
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
      ['planned-early', AUGUST, None, EARLY, ALPHA, 0.86],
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
          rows=[['new-entity', CREATED, ALPHA, at_cosine(0.9, 1)], ['old-entity', OLD, ALPHA, at_cosine(0.99, 2)]]
          + [['older-entity-' + str(i), OLD, ALPHA, at_cosine(0.97, 3 + i)] for i in range(5)],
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
  OCTOBER = '2026-10-01T00:00:00+00:00'
  MID_MAY = '2026-05-15T00:00:00+00:00'
  LONG_AGO = '2025-12-01T00:00:00+00:00'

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

  async def facts(restriction, limit=10, wrapped=True, group_ids=['g']):
      function = search_module.edge_similarity_search
      function = function if wrapped else function._gralkor_original
      found = await function(g.driver, QUERY, None, None, restriction, group_ids, limit, 0.5)
      return [record.uuid for record in found]

  async def entities(restriction, limit=10, group_ids=['g']):
      found = await search_module.node_similarity_search(g.driver, QUERY, restriction, group_ids, limit, 0.5)
      return [record.uuid for record in found]

  async def episodes(restriction, limit=10):
      found = await search_module.episode_fulltext_search(g.driver, 'amber', restriction, ['g'], limit)
      return [record.content for record in found]
  """

  @recent_facts ["true-recently", "true-in-august", "told-recently", "created-recently"]
  @event_facts @recent_facts ++ ["planned-early"]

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
      assert Enum.sort(found) == Enum.sort(@event_facts)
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
      assert wrapped == ["true-recently", "true-in-august", "created-recently", "planned-early"]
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
      assert String.to_integer(read) == 7
    end
  end

  describe "when a search runs with both an earliest creation time and an earliest event time" do
    setup [:start_real_embedded_pool, :seed_with_vector_indexes]

    test "then a fact or an entity is admitted only when it passes both, whichever of the two times is later",
         %{instance: instance} do
      assert instance |> run("facts(Filters(since=OCTOBER, happened_since=BOUND))") |> Enum.sort() ==
               ["created-recently", "told-recently", "true-recently"]

      assert instance |> run("facts(Filters(since=MID_MAY, happened_since=BOUND))") |> Enum.sort() ==
               Enum.sort(@recent_facts)

      assert run(instance, "entities(Filters(since=OCTOBER, happened_since=LONG_AGO))") ==
               ["new-entity"]

      assert run(instance, "entities(Filters(since=LONG_AGO, happened_since=OCTOBER))") ==
               ["new-entity"]

      assert length(run(instance, "entities(Filters(since=LONG_AGO, happened_since=LONG_AGO))")) ==
               7
    end

    test "and an episode is admitted only when it passes both", %{instance: instance} do
      assert run(instance, "episodes(Filters(since=OCTOBER, happened_since=BOUND))") ==
               ["amber recent event"]

      assert instance
             |> run("episodes(Filters(since=MID_MAY, happened_since=BOUND))")
             |> Enum.sort() == ["amber recent event", "amber recent event in august"]
    end
  end

  describe "when a search runs with both an earliest creation time and an earliest event time > while the graph's vector indexes are built" do
    setup [:start_real_embedded_pool, :seed_with_vector_indexes]

    test "then both times are applied to what the vector indexes give, inside the same query, before its limit",
         %{instance: instance} do
      assert_both_times_applied_to_lookups(instance)
    end

    test "and the exact queries that answer when too few candidates pass apply both times",
         %{instance: instance} do
      assert_exact_fallbacks_apply_both_times(instance)
    end

    test "and a lookup that answers alone admits only memory passing both times, whichever is later",
         %{instance: instance} do
      assert_lookups_alone_apply_both_times(instance)
    end
  end

  describe "when a memory search, which names no group, runs without vector indexes > where only an earliest creation time is supplied" do
    setup [:start_real_embedded_pool, :seed_without_vector_indexes]

    test "then the fact query reads through a range index only the facts created at or after it, before it binds any entity",
         %{instance: instance} do
      assert fact_index_reads(instance, "Filters(since=BOUND)") == 6
    end

    test "and the entity query reads through a range index only the entities created at or after it",
         %{instance: instance} do
      assert entity_index_reads(instance, "Filters(since=BOUND)") == 1
    end
  end

  describe "when a memory search, which names no group, runs without vector indexes > where only an earliest event time is supplied" do
    setup [:start_real_embedded_pool, :seed_without_vector_indexes]

    test "then the fact query reads through range indexes only the facts with a time at or after it, before it binds any entity",
         %{instance: instance} do
      assert fact_index_reads(instance, "Filters(happened_since=BOUND)") == 7
    end

    test "and the entity query reads through a range index only the entities created at or after it",
         %{instance: instance} do
      assert entity_index_reads(instance, "Filters(happened_since=BOUND)") == 1
    end
  end

  describe "when a memory search, which names no group, runs without vector indexes > where both times are supplied" do
    setup [:start_real_embedded_pool, :seed_without_vector_indexes]

    test "then the fact query returns, in order, what the graph library's own query returns, whichever time is later",
         %{instance: instance} do
      assert_both_times_fact_query_matches_own(instance)
    end

    test "and the fact query reads through a range index only the facts the later time admits, before it binds any entity",
         %{instance: instance} do
      assert fact_index_reads(instance, "Filters(since=OCTOBER, happened_since=BOUND)") == 5
      assert fact_index_reads(instance, "Filters(since=MID_MAY, happened_since=BOUND)") == 7
      assert fact_index_reads(instance, "Filters(since=OCTOBER, happened_since=LONG_AGO)") == 5
      assert fact_index_reads(instance, "Filters(since=LONG_AGO, happened_since=OCTOBER)") == 5
    end

    test "and the earlier time is checked on each fact read, in a form no range index serves",
         %{instance: instance} do
      assert_earlier_time_checked_per_fact(instance)
    end

    test "and when the times are equal, the earliest creation time is the one read through a range index",
         %{instance: instance} do
      assert_equal_times_read_creation_time_through_index(instance)
    end

    test "and the entity query reads through a range index only the entities created at or after the later time",
         %{instance: instance} do
      assert entity_index_reads(instance, "Filters(since=OCTOBER, happened_since=LONG_AGO)") == 1
      assert entity_index_reads(instance, "Filters(since=LONG_AGO, happened_since=OCTOBER)") == 1
      assert entity_index_reads(instance, "Filters(since=LONG_AGO, happened_since=LONG_AGO)") == 7
    end
  end

  describe "when a memory search with both times runs while the facts' reference times have no range index, as during a rebuild" do
    setup [:start_real_embedded_pool, :seed_without_vector_indexes, :drop_reference_time_index]

    test "then the fact query reads through the creation-time range index, whichever time is later",
         %{instance: instance} do
      assert_creation_time_read_through_index(instance)
    end

    test "and the fact query returns, in order, what the graph library's own query returns",
         %{instance: instance} do
      assert_both_times_fact_query_matches_own(instance)
    end
  end

  defp assert_both_times_applied_to_lookups(instance) do
    for {kind, restriction} <- both_times_searches() do
      {_found, sent} = run(instance, "recorded(lambda: #{kind}(#{restriction}, group_ids=None))")
      [lookup] = Enum.filter(sent, &(&1["cypher"] =~ "db.idx.vector"))
      cypher = lookup["cypher"]
      {limit, _} = :binary.match(cypher, "LIMIT $limit")

      for parameter <- ["$gralkor_since", "$gralkor_happened_since"] do
        {at, _} = :binary.match(cypher, parameter)
        assert at < limit, "#{kind} #{restriction} #{parameter}"

        if kind == "facts" do
          {start_node, _} = :binary.match(cypher, "startNode(e)")
          assert at < start_node, "#{restriction} #{parameter}"
        end
      end
    end
  end

  defp assert_exact_fallbacks_apply_both_times(instance) do
    expected = %{
      "Filters(since=OCTOBER, happened_since=BOUND)" => %{
        "facts" => ["true-recently", "told-recently", "created-recently"],
        "entities" => ["new-entity"]
      },
      "Filters(since=MID_MAY, happened_since=BOUND)" => %{
        "facts" => @recent_facts,
        "entities" => ["new-entity"]
      }
    }

    for {kind, restriction} <- both_times_searches() do
      {found, sent} = run(instance, "recorded(lambda: #{kind}(#{restriction}, group_ids=None))")
      assert Enum.any?(sent, &(&1["cypher"] =~ "db.idx.vector")), "#{kind} #{restriction}"
      [exact] = Enum.filter(sent, &(&1["cypher"] =~ "vec.cosineDistance"))
      assert exact["cypher"] =~ "$gralkor_since", "#{kind} #{restriction}"
      assert exact["cypher"] =~ "$gralkor_happened_since", "#{kind} #{restriction}"
      assert found == expected[restriction][kind], "#{kind} #{restriction}"
    end
  end

  # A fact created on 2026-01-01 that tells of August lies nearest the query,
  # so that only the earliest creation time rejects it. With a limit no larger
  # than the memory that passes both times, the lookup answers without the
  # exact query, so every rejection below is the lookup's own.
  defp assert_lookups_alone_apply_both_times(instance) do
    graph_query(
      instance,
      "MATCH (n:Entity {uuid: 'new-entity'}) " <>
        "CREATE (n)-[e:RELATES_TO {uuid: 'planned-long-ago', name: 'OWNS', fact: 'planned-long-ago', " <>
        "group_id: 'g', episodes: [], created_at: '2026-01-01T00:00:00+00:00', " <>
        "valid_at: '2026-08-01T00:00:00+00:00', _gralkor_writers: ['lens:alpha']}]->(n) " <>
        "SET e.fact_embedding = vecf32([0.995, 0.0998749, 0.0])"
    )

    for {search, expected} <- [
          # happened_since later: planned-long-ago and planned-early fail only since,
          # true-long-ago and told-long-ago (0.99) only happened_since.
          {"facts(Filters(since=MID_MAY, happened_since=BOUND), limit=3, group_ids=None)",
           ["true-recently", "true-in-august", "told-recently"]},
          # since later: true-in-august (0.89) fails only since, true-long-ago and
          # told-long-ago only happened_since.
          {"facts(Filters(since=OCTOBER, happened_since=BOUND), limit=2, group_ids=None)",
           ["true-recently", "told-recently"]},
          {"entities(Filters(since=OCTOBER, happened_since=LONG_AGO), limit=1, group_ids=None)",
           ["new-entity"]},
          {"entities(Filters(since=LONG_AGO, happened_since=OCTOBER), limit=1, group_ids=None)",
           ["new-entity"]}
        ] do
      {found, sent} = run(instance, "recorded(lambda: #{search})")
      assert Enum.any?(sent, &(&1["cypher"] =~ "db.idx.vector")), search
      refute Enum.any?(sent, &(&1["cypher"] =~ "vec.cosineDistance")), search
      assert found == expected, search
    end

    for search <- [
          "Filters(since=MID_MAY, happened_since=BOUND), limit=3, group_ids=None",
          "Filters(since=OCTOBER, happened_since=BOUND), limit=2, group_ids=None"
        ] do
      [wrapped, own] =
        run(instance, """
        async def both():
            return [await facts(#{search}), await facts(#{search}, wrapped=False)]
        both()
        """)

      assert wrapped == own, search
    end
  end

  defp assert_both_times_fact_query_matches_own(instance) do
    for {restriction, expected} <- [
          {"Filters(since=OCTOBER, happened_since=BOUND)",
           ["true-recently", "told-recently", "created-recently"]},
          {"Filters(since=MID_MAY, happened_since=BOUND)", @recent_facts},
          {"Filters(since=BOUND, happened_since=BOUND)", @recent_facts}
        ] do
      [wrapped, own] =
        run(instance, """
        async def both():
            restriction = #{restriction}
            return [
                await facts(restriction, group_ids=None),
                await facts(restriction, wrapped=False, group_ids=None),
            ]
        both()
        """)

      assert wrapped == own, restriction
      assert wrapped == expected, restriction
    end
  end

  defp assert_earlier_time_checked_per_fact(instance) do
    for {restriction, later, earlier} <- [
          {"Filters(since=OCTOBER, happened_since=BOUND)", "$gralkor_since",
           "$gralkor_happened_since"},
          {"Filters(since=MID_MAY, happened_since=BOUND)", "$gralkor_happened_since",
           "$gralkor_since"}
        ] do
      served = time_clauses_served_by_index(instance, restriction)
      assert Enum.any?(served, fn {clause, indexed} -> clause =~ later and indexed end)

      earlier_clauses = Enum.filter(served, fn {clause, _} -> clause =~ earlier end)
      assert earlier_clauses != [], restriction
      refute Enum.any?(earlier_clauses, fn {_, indexed} -> indexed end), restriction
    end
  end

  defp assert_creation_time_read_through_index(instance) do
    refute "reference_time" in fact_index_properties(instance)

    for {restriction, read} <- [
          {"Filters(since=MID_MAY, happened_since=BOUND)", 6},
          {"Filters(since=OCTOBER, happened_since=BOUND)", 5},
          {"Filters(since=BOUND, happened_since=OCTOBER)", 6}
        ] do
      served = time_clauses_served_by_index(instance, restriction)
      assert Enum.any?(served, fn {clause, indexed} -> clause =~ "$gralkor_since" and indexed end),
             restriction

      assert fact_index_reads(instance, restriction) == read, restriction
    end
  end

  defp assert_equal_times_read_creation_time_through_index(instance) do
    served = time_clauses_served_by_index(instance, "Filters(since=BOUND, happened_since=BOUND)")

    assert Enum.any?(served, fn {clause, indexed} -> clause =~ "$gralkor_since" and indexed end)

    refute Enum.any?(served, fn {clause, indexed} ->
             clause =~ "$gralkor_happened_since" and indexed
           end)

    assert fact_index_reads(instance, "Filters(since=BOUND, happened_since=BOUND)") == 6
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

  defp seed_without_vector_indexes(%{pid: pid}) do
    instance = GraphitiPool.for(pid, "events")
    graph_query(instance, "DROP VECTOR INDEX FOR ()-[e:RELATES_TO]-() ON (e.fact_embedding)")
    graph_query(instance, "DROP VECTOR INDEX FOR (n:Entity) ON (n.name_embedding)")

    assert eventually(fn ->
             instance
             |> graph_query("CALL db.indexes() YIELD types RETURN types")
             |> Enum.all?(
               &(not Enum.any?(Map.values(&1["types"]), fn types -> "VECTOR" in types end))
             )
           end)

    Gralkor.Python.run_coroutine(@seeding, %{"g" => instance})
    assert eventually(fn -> indexes_operational?(instance) end)
    %{instance: instance}
  end

  defp both_times_searches do
    for kind <- ["facts", "entities"],
        restriction <- [
          "Filters(since=OCTOBER, happened_since=BOUND)",
          "Filters(since=MID_MAY, happened_since=BOUND)"
        ],
        do: {kind, restriction}
  end

  # The records the range index scan of the memory search's fact query reads,
  # after checking that the time restrictions come before the query binds any
  # entity and that no scan of every node is made.
  defp fact_index_reads(instance, restriction) do
    {_found, sent} =
      run(instance, "recorded(lambda: facts(#{restriction}, group_ids=None))")

    [query] = Enum.filter(sent, &(&1["cypher"] =~ "MATCH ()-[e:RELATES_TO]->()"))
    cypher = query["cypher"]
    refute cypher =~ "group_id IN"
    {start_node, _} = :binary.match(cypher, "startNode(e)")

    for {parameter, _} <- time_parameters(query) do
      {at, _} = :binary.match(cypher, "$" <> parameter)
      assert at < start_node
    end

    plan = profile(instance, cypher, Map.put(query, "search_vector", [1.0, 0.0, 0.0]))
    refute plan =~ "All Node Scan"
    refute plan =~ "Label Scan"
    [_, read] = Regex.run(~r/Edge By Index Scan[^\n]*Records produced: (\d+)/, plan)
    String.to_integer(read)
  end

  defp entity_index_reads(instance, restriction) do
    {_found, sent} =
      run(instance, "recorded(lambda: entities(#{restriction}, group_ids=None))")

    [query] = Enum.filter(sent, &(&1["cypher"] =~ "MATCH (n:Entity)"))
    refute query["cypher"] =~ "group_id IN"
    plan = profile(instance, query["cypher"], Map.put(query, "search_vector", [1.0, 0.0, 0.0]))
    refute plan =~ "Label Scan"
    refute plan =~ "All Node Scan"
    [_, read] = Regex.run(~r/Node By Index Scan[^\n]*Records produced: (\d+)/, plan)
    String.to_integer(read)
  end

  # Each top-level restriction of the fact query's first WHERE that names a
  # time, and whether FalkorDB, asked for the facts that restriction alone
  # admits, reads them through a range index.
  defp time_clauses_served_by_index(instance, restriction) do
    {_found, sent} =
      run(instance, "recorded(lambda: facts(#{restriction}, group_ids=None))")

    [query] = Enum.filter(sent, &(&1["cypher"] =~ "MATCH ()-[e:RELATES_TO]->()"))
    [_, after_where] = String.split(query["cypher"], "WHERE ", parts: 2)
    [where | _] = String.split(after_where, "\n", parts: 2)
    parameters = Map.new(time_parameters(query))

    where
    |> top_level_conjuncts()
    |> Enum.filter(&(&1 =~ "$gralkor_since" or &1 =~ "$gralkor_happened_since"))
    |> Enum.map(fn clause ->
      plan =
        explain(instance, "MATCH ()-[e:RELATES_TO]->() WHERE #{clause} RETURN e.uuid", parameters)

      {clause, plan =~ "Index Scan"}
    end)
  end

  defp time_parameters(query) do
    Enum.filter(query, fn {key, _} -> key in ["gralkor_since", "gralkor_happened_since"] end)
  end

  defp top_level_conjuncts(where), do: conjuncts(where, 0, "", [])

  defp conjuncts(<<>>, _depth, current, found), do: Enum.reverse([current | found])

  defp conjuncts(<<" AND ", rest::binary>>, 0, current, found),
    do: conjuncts(rest, 0, "", [current | found])

  defp conjuncts(<<"(", rest::binary>>, depth, current, found),
    do: conjuncts(rest, depth + 1, current <> "(", found)

  defp conjuncts(<<")", rest::binary>>, depth, current, found),
    do: conjuncts(rest, depth - 1, current <> ")", found)

  defp conjuncts(<<character::utf8, rest::binary>>, depth, current, found),
    do: conjuncts(rest, depth, current <> <<character::utf8>>, found)

  defp drop_reference_time_index(%{instance: instance}) do
    graph_query(instance, "DROP INDEX FOR ()-[e:RELATES_TO]-() ON (e.reference_time)")

    assert eventually(fn ->
             not ("reference_time" in fact_index_properties(instance)) and
               indexes_operational?(instance)
           end)

    :ok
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

  # Seven facts carry a time at or after the bound in one of the three fields;
  # the other thirty-one carry none, and the index scan reads only the seven.
  defp profile(instance, cypher, params), do: plan(instance, "profile", cypher, params)

  defp explain(instance, cypher, params), do: plan(instance, "explain", cypher, params)

  defp plan(instance, mode, cypher, params) do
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
        plan = await getattr(graph, text(mode))(text(cypher), arguments)
        return "\\n".join(plan.plan)
    profiled()
    """
    |> Gralkor.Python.run_coroutine(%{
      "g" => instance,
      "mode" => mode,
      "cypher" => cypher,
      "params" => params
    })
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
