defmodule Gralkor.Destination.StorageTest do
  use ExUnit.Case, async: true

  alias Gralkor.Artefact
  alias Gralkor.Destination
  alias Gralkor.Destination.Storage

  defmodule FourArgumentStorage do
    def put_artefact(output, reflection_name, operator_id, artefact) do
      send(self(), {:put_four, output, reflection_name, operator_id, artefact})
      :ok
    end
  end

  defmodule FiveArgumentStorage do
    def put_artefact(output, reflection_name, operator_id, artefact) do
      send(self(), {:put_four, output, reflection_name, operator_id, artefact})
      :ok
    end

    def put_artefact(output, reflection_name, operator_id, artefact, opts) do
      send(self(), {:put_five, output, reflection_name, operator_id, artefact, opts})
      :ok
    end
  end

  describe "when an artefact is put with no reference time" do
    test "then the selected storage receives the output, Reflection name, operator, and artefact through its four-argument put" do
      output = output()
      artefact = artefact()

      assert :ok =
               Storage.put_artefact(output, "review", "operator-one", artefact,
                 storage: FiveArgumentStorage
               )

      assert_received {:put_four, ^output, "review", "operator-one", ^artefact}
      refute_received {:put_five, _, _, _, _, _}
    end

    test "and a storage that implements only the four-argument put stores it" do
      artefact = artefact()

      assert :ok =
               Storage.put_artefact(output(), "review", "operator-one", artefact,
                 storage: FourArgumentStorage
               )

      assert_received {:put_four, _output, "review", "operator-one", ^artefact}
    end

    test "and an explicit nil reference time is the same as none" do
      artefact = artefact()

      assert :ok =
               Storage.put_artefact(output(), "review", "operator-one", artefact,
                 storage: FourArgumentStorage,
                 reference_time: nil
               )

      assert_received {:put_four, _output, "review", "operator-one", ^artefact}
    end
  end

  describe "when an artefact is put with a reference time" do
    test "then the selected storage receives the output, Reflection name, operator, artefact, and that reference time through its five-argument put" do
      output = output()
      artefact = artefact()
      told_of = ~U[2025-11-10 18:32:05.250000Z]

      assert :ok =
               Storage.put_artefact(output, "review", "operator-one", artefact,
                 storage: FiveArgumentStorage,
                 reference_time: told_of
               )

      assert_received {:put_five, ^output, "review", "operator-one", ^artefact,
                       [reference_time: ^told_of]}

      refute_received {:put_four, _, _, _, _}
    end

    test "and the reference time reaches the storage unchanged, whatever its time zone" do
      told_of = %{
        ~U[2025-11-10 22:32:05Z]
        | utc_offset: 4 * 3600,
          zone_abbr: "+04",
          time_zone: "Etc/GMT-4"
      }

      assert :ok =
               Storage.put_artefact(output(), "review", "operator-one", artefact(),
                 storage: FiveArgumentStorage,
                 reference_time: told_of
               )

      assert_received {:put_five, _, _, _, _, [reference_time: ^told_of]}
    end
  end

  describe "if an artefact is put with a reference time that is not a date and time with a time zone" do
    test "then an argument error names the reference time and its rejected value" do
      for value <- rejected_reference_times() do
        error =
          assert_raise ArgumentError, fn ->
            Storage.put_artefact(output(), "review", "operator-one", artefact(),
              storage: FiveArgumentStorage,
              reference_time: value
            )
          end

        assert error.message =~ "reference_time"
        assert error.message =~ inspect(value)
      end
    end

    test "and the storage receives nothing" do
      for value <- rejected_reference_times() do
        assert_raise ArgumentError, fn ->
          Storage.put_artefact(output(), "review", "operator-one", artefact(),
            storage: FiveArgumentStorage,
            reference_time: value
          )
        end
      end

      refute_received {:put_four, _, _, _, _}
      refute_received {:put_five, _, _, _, _, _}
    end
  end

  describe "if an artefact is put with a reference time to a storage that implements only the four-argument put" do
    test "then the put returns an error naming the reference time and that storage" do
      assert {:error, {:reference_time_unsupported, FourArgumentStorage}} =
               Storage.put_artefact(output(), "review", "operator-one", artefact(),
                 storage: FourArgumentStorage,
                 reference_time: ~U[2025-11-10 18:32:05Z]
               )
    end

    test "and the storage receives nothing" do
      Storage.put_artefact(output(), "review", "operator-one", artefact(),
        storage: FourArgumentStorage,
        reference_time: ~U[2025-11-10 18:32:05Z]
      )

      refute_received {:put_four, _, _, _, _}
    end
  end

  describe "when a caller asks whether a storage can store an artefact with a reference time" do
    test "then a storage that implements the five-argument put is supported" do
      assert :ok = Storage.reference_time_support(storage: FiveArgumentStorage)
    end

    test "and a storage that implements only the four-argument put is reported with an error naming the reference time and that storage" do
      assert {:error, {:reference_time_unsupported, FourArgumentStorage}} =
               Storage.reference_time_support(storage: FourArgumentStorage)
    end

    test "and without a storage named, the configured Destination storage is the one asked about" do
      configured =
        Application.get_env(
          :jido_gralkor,
          :destination_storage,
          Gralkor.Destination.Storage.Graphiti
        )

      assert Storage.reference_time_support() ==
               Storage.reference_time_support(storage: configured)

      assert Storage.reference_time_support() == :ok
    end
  end

  defp rejected_reference_times do
    ["2025-11-10T18:32:00Z", ~N[2025-11-10 18:32:00], ~D[2025-11-10]]
  end

  defp output do
    %{
      kind: :destination,
      destination: %Destination{name: "observations"},
      ontology: Gralkor.DefaultOntology
    }
  end

  defp artefact, do: Artefact.new("stable-id", %{"summary" => "stored"})
end
