defmodule Gralkor.Destination.Storage.GraphitiArtefactTest do
  use ExUnit.Case, async: true

  alias Gralkor.Artefact
  alias Gralkor.Destination
  alias Gralkor.Destination.Storage.Graphiti

  describe "when Graphiti Destination storage receives an artefact" do
    test "then it uses the output Destination group, serialized producer-independent artefact content, Reflection source provenance, and output ontology" do
      artefact = artefact()
      test_pid = self()

      add_episode = fn group, content, source, ontology, opts ->
        send(test_pid, {:add_episode, group, content, source, ontology, opts})
        :ok
      end

      assert :ok =
               Graphiti.put_artefact(
                 output(),
                 "review",
                 "operator-one",
                 artefact,
                 [],
                 add_episode
               )

      assert_receive {:add_episode, "observations", content, "reflection:review",
                      Gralkor.DefaultOntology, _opts}

      assert Jason.decode!(content) == %{
               "id" => "stable-id",
               "payload" => %{"summary" => "stored"}
             }
    end

    test "and it supplies the artefact identifier as the requested episode UUID" do
      artefact = artefact()
      test_pid = self()

      add_episode = fn group, content, source, ontology, opts ->
        send(test_pid, {:add_episode, group, content, source, ontology, opts})
        :ok
      end

      assert :ok =
               Graphiti.put_artefact(
                 output(),
                 "review",
                 "operator-one",
                 artefact,
                 [],
                 add_episode
               )

      assert_receive {:add_episode, "observations", _content, "reflection:review",
                      Gralkor.DefaultOntology, opts}

      assert opts[:uuid] == "stable-id"
    end

    test "and it supplies the artefact as a structured record" do
      artefact = artefact()
      test_pid = self()

      add_episode = fn group, content, source, ontology, opts ->
        send(test_pid, {:add_episode, group, content, source, ontology, opts})
        :ok
      end

      assert :ok =
               Graphiti.put_artefact(
                 output(),
                 "review",
                 "operator-one",
                 artefact,
                 [],
                 add_episode
               )

      assert_receive {:add_episode, "observations", _content, "reflection:review",
                      Gralkor.DefaultOntology, opts}

      assert opts[:source_kind] == :structured_record
    end
  end

  describe "when Graphiti Destination storage receives an artefact > while a reference time is supplied with the artefact" do
    test "then it supplies that reference time unchanged as the episode's reference time" do
      told_of = %{
        ~U[2025-11-10 22:32:05Z]
        | utc_offset: 4 * 3600,
          zone_abbr: "+04",
          time_zone: "Etc/GMT-4"
      }

      assert :ok =
               Graphiti.put_artefact(
                 output(),
                 "review",
                 "operator-one",
                 artefact(),
                 [reference_time: told_of],
                 recording_add_episode(self())
               )

      assert_receive {:add_episode, "observations", _content, "reflection:review",
                      Gralkor.DefaultOntology, opts}

      assert opts[:reference_time] == told_of
      assert opts[:uuid] == "stable-id"
      assert opts[:source_kind] == :structured_record
    end
  end

  describe "when Graphiti Destination storage receives an artefact > while no reference time is supplied with the artefact" do
    test "then it supplies no reference time, so the episode is dated by the time of the write" do
      for opts <- [[], [reference_time: nil]] do
        assert :ok =
                 Graphiti.put_artefact(
                   output(),
                   "review",
                   "operator-one",
                   artefact(),
                   opts,
                   recording_add_episode(self())
                 )

        assert_receive {:add_episode, "observations", _content, "reflection:review",
                        Gralkor.DefaultOntology, episode_opts}

        refute Keyword.has_key?(episode_opts, :reference_time)
        assert episode_opts == [uuid: "stable-id", source_kind: :structured_record]
      end
    end
  end

  defp recording_add_episode(test_pid) do
    fn group, content, source, ontology, opts ->
      send(test_pid, {:add_episode, group, content, source, ontology, opts})
      :ok
    end
  end

  describe "when Graphiti reports an episode conflict for an artefact output" do
    test "then Destination storage reports the corresponding artefact conflict" do
      add_episode = fn _group, _content, _source, _ontology, _opts ->
        {:error, {:episode_conflict, "stable-id"}}
      end

      assert {:error, {:artefact_conflict, "stable-id"}} =
               Graphiti.put_artefact(
                 output(),
                 "review",
                 "operator-one",
                 artefact(),
                 [],
                 add_episode
               )
    end
  end

  describe "when Graphiti Destination storage looks up an artefact identifier > while the matching episode contains that artefact and durable extraction completion is recorded" do
    test "then it returns the matching deserialized artefact" do
      artefact = artefact()

      get_episode = fn "observations", "stable-id" ->
        {:ok,
         %{
           content: Jason.encode!(Map.from_struct(artefact)),
           extraction_complete: true
         }}
      end

      assert {:ok, ^artefact} =
               Graphiti.get_artefact(
                 output(),
                 "review",
                 "operator-one",
                 "stable-id",
                 get_episode
               )
    end
  end

  describe "when Graphiti Destination storage looks up an artefact identifier > while the matching episode contains that artefact but durable extraction completion is absent" do
    test "then lookup returns the incomplete artefact for Destination storage to resume without rerunning the Runner" do
      assert_incomplete_lookup()
    end
  end

  describe "when Graphiti Destination storage looks up an artefact identifier > while the episode is missing" do
    test "then lookup reports not found" do
      get_episode = fn "observations", "missing" -> {:error, :not_found} end

      assert {:error, :not_found} =
               Graphiti.get_artefact(
                 output(),
                 "review",
                 "operator-one",
                 "missing",
                 get_episode
               )
    end
  end

  describe "when Graphiti Destination storage looks up an artefact identifier > while the episode body identifies another artefact" do
    test "then lookup reports an artefact conflict" do
      mismatched_id = %{artefact() | id: "another-id"}

      for stored <- [mismatched_id] do
        get_episode = fn "observations", "stable-id" ->
          {:ok,
           %{
             content: Jason.encode!(Map.from_struct(stored)),
             extraction_complete: true
           }}
        end

        assert {:error, {:artefact_conflict, "stable-id"}} =
                 Graphiti.get_artefact(
                   output(),
                   "review",
                   "operator-one",
                   "stable-id",
                   get_episode
                 )
      end
    end
  end

  describe "when Graphiti Destination storage looks up an artefact identifier > while the episode body is not a valid artefact record" do
    test "then lookup reports an invalid artefact" do
      for content <- [
            "not JSON",
            "{}",
            ~s({"id":"stable-id"}),
            ~s({"id":"stable-id","payload":{},"extra":true}),
            ~s({"id":"stable-id","payload":42}),
            ~s({"id":"stable-id","payload":null}),
            ~s({"id":"","payload":{}})
          ] do
        get_episode = fn "observations", "stable-id" -> {:ok, %{content: content}} end

        assert {:error, {:invalid_artefact, "stable-id"}} =
                 Graphiti.get_artefact(
                   output(),
                   "review",
                   "operator-one",
                   "stable-id",
                   get_episode
                 )
      end
    end
  end

  describe "if the episode boundary fails during an artefact write or lookup" do
    test "then Destination storage returns that failure unchanged" do
      add_episode = fn _, _, _, _, _ -> {:error, :storage_unavailable} end
      get_episode = fn _, _ -> {:error, :storage_unavailable} end

      assert {:error, :storage_unavailable} =
               Graphiti.put_artefact(
                 output(),
                 "review",
                 "operator-one",
                 artefact(),
                 [],
                 add_episode
               )

      assert {:error, :storage_unavailable} =
               Graphiti.get_artefact(output(), "review", "operator-one", "stable-id", get_episode)
    end
  end

  defp assert_incomplete_lookup do
    artefact = artefact()

    get_episode = fn "observations", "stable-id" ->
      {:ok,
       %{
         content: Jason.encode!(Map.from_struct(artefact)),
         extraction_complete: false
       }}
    end

    assert {:error, {:incomplete_artefact, ^artefact}} =
             Graphiti.get_artefact(
               output(),
               "review",
               "operator-one",
               "stable-id",
               get_episode
             )
  end

  defp output,
    do: %{
      kind: :destination,
      destination: %Destination{name: "observations"},
      ontology: Gralkor.DefaultOntology
    }

  describe "when Graphiti Destination storage searches a Destination" do
    test "then the pool is asked for the Destination's group with the limits, entity types as node labels, edge types, included and excluded writers, and the earliest creation and event times" do
      test_pid = self()

      assert {:ok, %{facts: [], nodes: [], episodes: []}} =
               Graphiti.search(
                 %Destination{name: "personal"},
                 "operator-one",
                 "amber",
                 [
                   limits: %{facts: 20, nodes: 20, episodes: 5},
                   entity_types: ["Project"],
                   edge_types: ["OWNS"],
                   writers: ["lens:alpha", "direct"],
                   excluded_writers: ["lens:beta"],
                   since: ~U[2026-06-01 00:00:00Z],
                   happened_since: ~U[2026-05-01 00:00:00Z]
                 ],
                 recording_search_memory(test_pid)
               )

      assert_receive {:search_memory, "personal/operator-one", "amber",
                      %{facts: 20, nodes: 20, episodes: 5}, opts}

      assert opts == [
               node_labels: ["Project"],
               edge_types: ["OWNS"],
               writers: ["lens:alpha", "direct"],
               excluded_writers: ["lens:beta"],
               since: ~U[2026-06-01 00:00:00Z],
               happened_since: ~U[2026-05-01 00:00:00Z]
             ]
    end

    test "and an absent selector is forwarded as nil" do
      test_pid = self()

      assert {:ok, _} =
               Graphiti.search(
                 %Destination{name: "observations"},
                 "operator-one",
                 "amber",
                 [limits: Gralkor.Search.limits()],
                 recording_search_memory(test_pid)
               )

      assert_receive {:search_memory, "observations", "amber", _limits, opts}

      assert opts == [
               node_labels: nil,
               edge_types: nil,
               writers: nil,
               excluded_writers: nil,
               since: nil,
               happened_since: nil
             ]
    end
  end

  defp recording_search_memory(test_pid) do
    fn group, query, limits, opts ->
      send(test_pid, {:search_memory, group, query, limits, opts})
      {:ok, %{facts: [], nodes: [], episodes: []}}
    end
  end

  defp artefact do
    %Artefact{
      id: "stable-id",
      payload: %{"summary" => "stored"}
    }
  end
end
