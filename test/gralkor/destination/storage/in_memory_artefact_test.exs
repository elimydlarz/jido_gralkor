defmodule Gralkor.Destination.Storage.InMemoryArtefactTest do
  use ExUnit.Case, async: false

  alias Gralkor.Artefact
  alias Gralkor.Destination
  alias Gralkor.Destination.Storage.InMemory

  setup do
    start_supervised!(InMemory)
    start_supervised!(Gralkor.Lens.Storage.InMemory)
    :ok
  end

  describe "when in-memory Destination storage receives a new artefact" do
    test "then it stores the artefact at the declared Destination output" do
      output = output()
      artefact = artefact("new-id", %{"summary" => "new"})

      assert :ok = InMemory.put_artefact(output, "review", "operator-one", artefact)

      assert {:ok, [^artefact]} =
               searched_artefacts(output.destination)

      assert {:ok, []} =
               searched_artefacts(%Destination{name: "global"})
    end

    test "and exact lookup returns that artefact" do
      output = output()
      artefact = artefact("new-id", %{"summary" => "new"})

      assert :ok = InMemory.put_artefact(output, "review", "operator-one", artefact)
      assert {:ok, ^artefact} = InMemory.get_artefact(output, "review", "operator-one", "new-id")
    end

    test "and Destination search returns it in insertion order" do
      output = output()
      earlier = artefact("earlier-id", %{"summary" => "earlier"})
      artefact = artefact("new-id", %{"summary" => "new"})

      assert :ok = InMemory.put_artefact(output, "review", "operator-one", earlier)
      assert :ok = InMemory.put_artefact(output, "review", "operator-one", artefact)

      assert {:ok, [^earlier, ^artefact]} =
               searched_artefacts(output.destination)
    end
  end

  describe "when in-memory Destination storage receives the same artefact identifier and immutable content repeatedly" do
    test "then every write succeeds" do
      output = output()
      artefact = artefact("stable-id", %{"summary" => "first"})

      assert :ok = InMemory.put_artefact(output, "review", "operator-one", artefact)
      assert :ok = InMemory.put_artefact(output, "review", "operator-one", artefact)
    end

    test "and exact lookup and Destination search retain exactly one copy at its original position" do
      output = output()
      first = artefact("stable-id", %{"summary" => "first"})
      second = artefact("other-id", %{"summary" => "second"})

      assert :ok = InMemory.put_artefact(output, "review", "operator-one", first)
      assert :ok = InMemory.put_artefact(output, "review", "operator-one", second)
      assert :ok = InMemory.put_artefact(output, "review", "operator-one", first)

      assert {:ok, ^first} =
               InMemory.get_artefact(output, "review", "operator-one", "stable-id")

      assert {:ok, [^first, ^second]} =
               searched_artefacts(output.destination)
    end

    test "and the stored artefact keeps the reference time of its first write, whatever reference time or none a later write supplies" do
      output = output()
      first = artefact("stable-id", %{"summary" => "first"})
      long_ago = ~U[2020-01-01 00:00:00Z]
      recently = DateTime.add(DateTime.utc_now(), -60)

      assert :ok =
               InMemory.put_artefact(output, "review", "operator-one", first,
                 reference_time: long_ago
               )

      assert :ok =
               InMemory.put_artefact(output, "review", "operator-one", first,
                 reference_time: recently
               )

      assert :ok = InMemory.put_artefact(output, "review", "operator-one", first)

      assert {:ok, []} = dated_at_artefacts(output.destination, ~U[2021-01-01 00:00:00Z])

      assert {:ok, [^first]} =
               dated_at_artefacts(output.destination, ~U[2019-12-31 00:00:00Z])
    end
  end

  describe "when in-memory Destination storage receives a new artefact with a reference time" do
    test "then a search with an earliest event time compares that reference time, not the time the artefact was stored" do
      output = output()
      told_of_long_ago = artefact("long-ago", %{"summary" => "long ago"})
      told_of_later = artefact("later", %{"summary" => "later"})
      long_ago = ~U[2020-01-01 00:00:00Z]
      later = DateTime.add(DateTime.utc_now(), 3600)

      assert :ok =
               InMemory.put_artefact(output, "review", "operator-one", told_of_long_ago,
                 reference_time: long_ago
               )

      assert :ok =
               InMemory.put_artefact(output, "review", "operator-one", told_of_later,
                 reference_time: later
               )

      assert {:ok, [^told_of_later]} =
               dated_at_artefacts(output.destination, DateTime.utc_now())

      assert {:ok, [^told_of_long_ago, ^told_of_later]} =
               dated_at_artefacts(output.destination, long_ago)
    end

    test "and a search with an earliest creation time compares the time the artefact was stored" do
      output = output()
      told_of_long_ago = artefact("long-ago", %{"summary" => "long ago"})
      before = DateTime.add(DateTime.utc_now(), -1)

      assert :ok =
               InMemory.put_artefact(output, "review", "operator-one", told_of_long_ago,
                 reference_time: ~U[2020-01-01 00:00:00Z]
               )

      assert {:ok, %{episodes: [%{artefact: %{id: "long-ago"}}]}} =
               InMemory.search(output.destination, "operator-one", "",
                 limits: Gralkor.Search.limits(),
                 ingested_at: before
               )

      assert {:ok, %{episodes: []}} =
               InMemory.search(output.destination, "operator-one", "",
                 limits: Gralkor.Search.limits(),
                 ingested_at: DateTime.add(DateTime.utc_now(), 3600)
               )
    end
  end

  describe "when in-memory Destination storage receives an existing artefact identifier with different immutable content" do
    test "then the write returns an artefact conflict" do
      output = output()
      original = artefact("stable-id", %{"summary" => "original"})
      conflict = artefact("stable-id", %{"summary" => "changed"})

      assert :ok = InMemory.put_artefact(output, "review", "operator-one", original)

      assert {:error, {:artefact_conflict, "stable-id"}} =
               InMemory.put_artefact(output, "review", "operator-one", conflict)
    end

    test "and exact lookup and Destination search retain the original unchanged" do
      output = output()
      original = artefact("stable-id", %{"summary" => "original"})
      conflict = artefact("stable-id", %{"summary" => "changed"})

      assert :ok = InMemory.put_artefact(output, "review", "operator-one", original)

      assert {:error, {:artefact_conflict, "stable-id"}} =
               InMemory.put_artefact(output, "review", "operator-one", conflict)

      assert {:ok, ^original} =
               InMemory.get_artefact(output, "review", "operator-one", "stable-id")

      assert {:ok, [^original]} =
               searched_artefacts(output.destination)
    end
  end

  describe "when in-memory Destination storage looks up an absent artefact identifier" do
    test "then lookup reports not found" do
      assert {:error, :not_found} =
               InMemory.get_artefact(output(), "review", "operator-one", "absent")
    end
  end

  describe "when in-memory Destination storage is searched with neither included writers nor an earliest creation time" do
    test "then facts and episodes of the Destination are returned within their limits" do
      seed_writers()

      assert {:ok, %{facts: facts, episodes: episodes}} =
               InMemory.search(%Destination{name: "observations"}, "operator-one", "q",
                 limits: %{facts: 2, nodes: 1, episodes: 3}
               )

      assert Enum.map(facts, & &1.fact) == ["alpha one", "beta one"]

      assert [%{artefact: %{id: "review-id"}}, %{content: "alpha one"}, %{content: "beta one"}] =
               episodes
    end

    test "and no nodes are returned because this backend extracts no entities" do
      seed_writers()

      assert {:ok, %{nodes: []}} =
               InMemory.search(%Destination{name: "observations"}, "operator-one", "q",
                 limits: Gralkor.Search.limits()
               )
    end
  end

  describe "when in-memory Destination storage is searched with writers included" do
    test "then only episodes written by an included writer are returned" do
      seed_writers()
      assert {:ok, %{episodes: episodes}} = writer_search(["lens:alpha"])
      assert Enum.map(episodes, & &1.content) == ["alpha one", "alpha two"]
      assert Enum.all?(episodes, &(&1.lens == "alpha"))

      assert {:ok, %{episodes: [%{artefact: %{id: "review-id"}}]}} =
               writer_search(["reflection:review"])

      assert {:ok, %{episodes: [%{content: "direct one", writer: :direct}]}} =
               writer_search(["direct"])

      assert {:ok, %{episodes: [%{content: "old one"}]}} = writer_search(["unknown"])

      assert {:ok, %{episodes: episodes}} = writer_search(["lens:*"])
      assert Enum.map(episodes, & &1.content) == ["alpha one", "beta one", "alpha two"]
    end

    test "and only facts drawn from those episodes are returned" do
      seed_writers()
      assert {:ok, %{facts: facts}} = writer_search(["lens:alpha"])
      assert Enum.map(facts, & &1.fact) == ["alpha one", "alpha two"]
    end

    test "and no nodes are returned" do
      seed_writers()
      assert {:ok, %{nodes: []}} = writer_search(["lens:alpha"])
    end

    test "but no episode by another writer contributes" do
      seed_writers()
      assert {:ok, %{facts: facts, episodes: episodes}} = writer_search(["lens:alpha"])

      refute Enum.any?(episodes, &Map.has_key?(&1, :artefact))
      refute Enum.any?(episodes, &(Map.get(&1, :writer) == :direct))
      refute Enum.any?(facts, &(&1.fact in ["direct one", "beta one", "old one"]))
    end
  end

  describe "when in-memory Destination storage is searched with an earliest creation time" do
    test "then only episodes stored at or after that time are returned" do
      ingested_at = seed_ages()

      assert {:ok, %{episodes: episodes}} = ingested_at_search(ingested_at)

      assert [%{artefact: %{id: "new-review"}} | lens_episodes] = episodes
      assert Enum.map(lens_episodes, & &1.content) == ["alpha new", "direct at", "beta new"]
    end

    test "and only facts drawn from those episodes are returned" do
      ingested_at = seed_ages()

      assert {:ok, %{facts: facts}} = ingested_at_search(ingested_at)
      assert Enum.map(facts, & &1.fact) == ["alpha new", "direct at", "beta new"]
    end

    test "and no nodes are returned" do
      ingested_at = seed_ages()
      assert {:ok, %{nodes: []}} = ingested_at_search(ingested_at)
    end

    test "and included and excluded writers further restrict the remaining episodes" do
      ingested_at = seed_ages()

      assert {:ok, %{facts: [%{fact: "alpha new"}], episodes: [%{content: "alpha new"}]}} =
               ingested_at_search(ingested_at, writers: ["lens:alpha"])

      assert {:ok, %{episodes: [%{artefact: %{id: "new-review"}}]}} =
               ingested_at_search(ingested_at, writers: ["reflection:*"])

      assert {:ok, %{facts: facts, episodes: [%{artefact: %{id: "new-review"}} | episodes]}} =
               ingested_at_search(ingested_at, excluded_writers: ["lens:alpha"])

      assert Enum.map(episodes, & &1.content) == ["direct at", "beta new"]
      assert Enum.map(facts, & &1.fact) == ["direct at", "beta new"]
    end
  end

  describe "when in-memory Destination storage is searched with an earliest event time" do
    test "then only episodes whose reference time is at or after that time are returned" do
      bound = seed_event_times()

      assert {:ok, %{episodes: episodes}} = event_time_search(bound)
      assert "alpha told recently" in episode_contents(episodes)
      refute "alpha told long ago" in episode_contents(episodes)
    end

    test "and an episode with no reference time is returned only when it was stored at or after that time" do
      bound = seed_event_times()

      assert {:ok, %{episodes: [%{artefact: %{id: "new-review"}} | episodes]}} =
               event_time_search(bound)

      assert "beta stored recently" in episode_contents(episodes)
      refute "direct stored long ago" in episode_contents(episodes)
    end

    test "and only facts drawn from those episodes are returned" do
      bound = seed_event_times()

      assert {:ok, %{facts: facts}} = event_time_search(bound)
      assert Enum.map(facts, & &1.fact) == ["alpha told recently", "beta stored recently"]
    end

    test "and an earliest creation time and included and excluded writers further restrict the remaining episodes" do
      bound = seed_event_times()

      assert {:ok,
              %{episodes: [%{artefact: %{id: "new-review"}}, %{content: "beta stored recently"}]}} =
               event_time_search(bound, ingested_at: bound)

      assert {:ok, %{episodes: [%{content: "alpha told recently"}]}} =
               event_time_search(bound, writers: ["lens:alpha"])

      assert {:ok, %{facts: [%{fact: "beta stored recently"}]}} =
               event_time_search(bound, excluded_writers: ["lens:alpha"])
    end
  end

  describe "when in-memory Destination storage is searched with an earliest creation time and an earliest event time" do
    test "then only episodes stored at or after the creation time that tell of a time at or after the event time are returned" do
      bound = seed_event_times()

      assert {:ok, %{facts: facts, episodes: episodes}} =
               event_time_search(bound, ingested_at: DateTime.add(bound, 1800))

      assert episode_contents(episodes) == ["beta stored recently"]
      assert Enum.map(facts, & &1.fact) == ["beta stored recently"]
    end

    test "and both times restrict the episodes whichever of the two is later" do
      bound = seed_event_times()
      dated_at = DateTime.add(bound, 1800)

      assert {:ok, %{episodes: episodes}} =
               event_time_search(dated_at, ingested_at: DateTime.add(bound, -7200))

      assert episode_contents(episodes) == ["alpha told recently", "beta stored recently"]

      assert {:ok, %{episodes: episodes}} =
               event_time_search(dated_at, ingested_at: DateTime.add(bound, -1800))

      assert episode_contents(episodes) == ["beta stored recently"]

      assert {:ok,
              %{episodes: [%{artefact: %{id: "new-review"}}, %{content: "beta stored recently"}]}} =
               event_time_search(DateTime.add(bound, -1800), ingested_at: bound)

      assert {:ok, %{episodes: episodes}} = event_time_search(DateTime.add(bound, -1800))
      assert "alpha told recently" in episode_contents(episodes)
    end
  end

  # One Destination holding an artefact stored before the returned time, an
  # artefact stored after it, and episodes whose reference time, or else whose
  # storing time, lies before or after it.
  defp seed_event_times do
    assert :ok =
             InMemory.put_artefact(
               output(),
               "review",
               "operator-one",
               artefact("old-review", %{"summary" => "old"})
             )

    Process.sleep(2)
    bound = DateTime.utc_now()
    earlier = DateTime.add(bound, -3600)
    later = DateTime.add(bound, 3600)

    for {content, writer, stored_at, reference_time} <- [
          {"alpha told recently", %{lens: "alpha"}, earlier, later},
          {"alpha told long ago", %{lens: "alpha"}, later, earlier},
          {"beta stored recently", %{lens: "beta"}, later, nil},
          {"direct stored long ago", %{writer: :direct}, earlier, nil}
        ] do
      add_episode(
        Map.merge(writer, %{
          content: content,
          source_description: "notes",
          stored_at: stored_at,
          reference_time: reference_time
        })
      )
    end

    assert :ok =
             InMemory.put_artefact(
               output(),
               "review",
               "operator-one",
               artefact("new-review", %{"summary" => "new"})
             )

    bound
  end

  defp event_time_search(bound, opts \\ []) do
    InMemory.search(
      %Destination{name: "observations"},
      "operator-one",
      "q",
      [limits: Gralkor.Search.limits(), dated_at: bound] ++ opts
    )
  end

  defp episode_contents(episodes),
    do: episodes |> Enum.map(&Map.get(&1, :content)) |> Enum.reject(&is_nil/1)

  # One Destination holding an artefact and episodes from two Lenses and a direct
  # write stored before the returned time, an episode stored exactly at it, and
  # episodes and an artefact stored after it.
  defp seed_ages do
    assert :ok =
             InMemory.put_artefact(
               output(),
               "review",
               "operator-one",
               artefact("old-review", %{"summary" => "old"})
             )

    Process.sleep(2)
    ingested_at = DateTime.utc_now()
    earlier = DateTime.add(ingested_at, -3600)
    later = DateTime.add(ingested_at, 3600)

    for {content, writer, stored_at} <- [
          {"alpha old", %{lens: "alpha"}, earlier},
          {"beta old", %{lens: "beta"}, earlier},
          {"direct old", %{writer: :direct}, earlier},
          {"alpha new", %{lens: "alpha"}, later},
          {"direct at", %{writer: :direct}, ingested_at},
          {"beta new", %{lens: "beta"}, later}
        ] do
      add_episode(
        Map.merge(writer, %{content: content, source_description: "notes", stored_at: stored_at})
      )
    end

    assert :ok =
             InMemory.put_artefact(
               output(),
               "review",
               "operator-one",
               artefact("new-review", %{"summary" => "new"})
             )

    ingested_at
  end

  defp ingested_at_search(ingested_at, opts \\ []) do
    InMemory.search(
      %Destination{name: "observations"},
      "operator-one",
      "q",
      [limits: Gralkor.Search.limits(), ingested_at: ingested_at] ++ opts
    )
  end

  # One Destination holding an artefact, two appending Lenses' episodes, and a
  # direct write.
  defp seed_writers do
    assert :ok =
             InMemory.put_artefact(
               output(),
               "review",
               "operator-one",
               artefact("review-id", %{"summary" => "reviewed"})
             )

    for {content, lens} <- [
          {"alpha one", "alpha"},
          {"beta one", "beta"},
          {"alpha two", "alpha"}
        ] do
      add_episode(%{content: content, lens: lens, source_description: "notes"})
    end

    add_episode(%{content: "direct one", source_description: "manual", writer: :direct})
    add_episode(%{content: "old one", source_description: "old"})
  end

  defp add_episode(episode),
    do: GenServer.call(Gralkor.Lens.Storage.InMemory, {:add, "observations", episode})

  defp writer_search(writers) do
    InMemory.search(%Destination{name: "observations"}, "operator-one", "q",
      limits: Gralkor.Search.limits(),
      writers: writers
    )
  end

  defp output,
    do: %{
      kind: :destination,
      destination: %Destination{name: "observations"},
      ontology: Gralkor.DefaultOntology
    }

  defp artefact(id, payload),
    do: %Artefact{id: id, payload: payload}

  defp dated_at_artefacts(destination, dated_at) do
    with {:ok, %{episodes: episodes}} <-
           InMemory.search(destination, "operator-one", "",
             limits: Gralkor.Search.limits(),
             dated_at: dated_at
           ) do
      {:ok, Enum.map(episodes, &struct!(Artefact, &1.artefact))}
    end
  end

  defp searched_artefacts(destination) do
    with {:ok, %{episodes: episodes}} <-
           InMemory.search(destination, "operator-one", "", limits: Gralkor.Search.limits()) do
      {:ok, Enum.map(episodes, &struct!(Artefact, &1.artefact))}
    end
  end
end
