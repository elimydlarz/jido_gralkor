defmodule JidoGralkor.RuntimeTest do
  use ExUnit.Case, async: false

  alias JidoGralkor.Runtime

  describe "when a runtime starts for an owning AgentServer PID with valid complete configuration" do
    test "then one runtime owns that agent's active configuration" do
      configuration = reflection_configuration()
      start_runtime(configuration)

      assert Runtime.snapshot(self()) == configuration
      assert Runtime.destination!(self(), "reviews").name == "reviews"
    end

    test "and the packaged Destinations and personal-chat Lens are available beside consumer definitions" do
      start_runtime(reflection_configuration())

      assert Enum.map(Runtime.destinations(self()), & &1.name) == [
               "personal",
               "global",
               "reviews"
             ]

      assert Runtime.lens!(self(), "personal-chat").name == "personal-chat"
      assert Runtime.reflection!(self(), "review").name == "review"
    end

    test "and admitted Reflection production and delivery run asynchronously under that runtime" do
      test_pid = self()

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts ->
          send(test_pid, {:production_started, self()})

          receive do
            :release -> {:ok, Gralkor.Artefact.new("async", %{})}
          end
        end,
        deliver_artefact: fn _output, _reflection, _operator, _artefact ->
          send(test_pid, {:delivery_process, self()})
          :ok
        end
      )

      runtime = :global.whereis_name({Runtime, self()})

      assert {:ok, "async-invocation"} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("async-invocation"),
                 &send(test_pid, {:reflection_callback, &1}),
                 []
               )

      assert_receive {:production_started, worker}
      refute worker == runtime
      {:dictionary, dictionary} = Process.info(worker, :dictionary)
      assert runtime in Keyword.fetch!(dictionary, :"$ancestors")
      refute_receive {:reflection_callback, _}
      send(worker, :release)
      assert_receive {:delivery_process, ^worker}
      assert_receive {:reflection_callback, %{outcome: :delivered}}
    end
  end

  describe "when the owning AgentServer stops for any reason" do
    test "then the runtime stops" do
      for reason <- [:normal, :shutdown, :kill, {:failure, :crashed}] do
        owner = start_owner()
        runtime = start_owned_runtime(owner, reason: reason)
        runtime_monitor = Process.monitor(runtime)

        send(owner, {:stop, reason})

        assert_receive {:DOWN, ^runtime_monitor, :process, ^runtime, _runtime_reason}
      end
    end

    test "and unfinished Reflection work ends without invoking its callback" do
      test_pid = self()

      for reason <- [:normal, :shutdown, :kill, {:failure, :crashed}] do
        owner = start_owner()

        start_owned_runtime(owner,
          reason: reason,
          run_reflection: blocking_reflection(test_pid)
        )

        assert {:ok, _} =
                 Runtime.submit_reflection(
                   owner,
                   "review",
                   invocation("owner-stopped"),
                   &send(test_pid, {:reflection_callback, &1}),
                   []
                 )

        assert_receive {:work_started, worker}
        worker_monitor = Process.monitor(worker)

        send(owner, {:stop, reason})

        assert_receive {:DOWN, ^worker_monitor, :process, ^worker, _worker_reason}
        refute_receive {:reflection_callback, _}, 100
      end

      owner = start_owner()
      owner_monitor = Process.monitor(owner)

      runtime =
        start_owned_runtime(owner,
          reason: :finishing_after_owner_stopped,
          run_reflection: releasable_reflection(test_pid),
          deliver_artefact: fn _output, _name, _operator_id, _artefact -> :ok end
        )

      assert {:ok, _} =
               Runtime.submit_reflection(
                 owner,
                 "review",
                 invocation("owner-stopped-while-finishing"),
                 &send(test_pid, {:reflection_callback, &1}),
                 []
               )

      assert_receive {:work_started, worker}
      worker_monitor = Process.monitor(worker)
      :ok = :sys.suspend(runtime)
      send(owner, {:stop, :normal})
      assert_receive {:DOWN, ^owner_monitor, :process, ^owner, :normal}

      send(worker, :release)

      assert_receive {:DOWN, ^worker_monitor, :process, ^worker, _worker_reason}
      refute_receive {:reflection_callback, _}, 100
      :ok = :sys.resume(runtime)
    end
  end

  describe "when a consumer replaces complete valid configuration" do
    test "then every definition is validated and resolved before activation" do
      configuration = reflection_configuration()
      start_runtime(configuration)

      late_failure = %{
        replacement_configuration("new")
        | lenses: [%{lens_configuration() | destination: "new"}],
          reflections: [
            hd(replacement_configuration("new").reflections),
            %{
              name: "late",
              outputs: [%{kind: :destination, destination: "undeclared"}],
              chain_of_thought: %{steps: []}
            }
          ]
      }

      assert {:error, {:unknown_destination, :reflections, "late", "undeclared"}} =
               Runtime.replace(self(), late_failure)

      assert Runtime.snapshot(self()) == configuration

      assert_raise ArgumentError, ~r/unknown_definition/, fn ->
        Runtime.destination!(self(), "new")
      end

      assert_raise ArgumentError, ~r/unknown_definition/, fn ->
        Runtime.lens!(self(), "custom")
      end

      assert [%{destination: %{name: "reviews"}}] = Runtime.reflection!(self(), "review").outputs
    end

    test "and the complete configuration becomes active as one snapshot" do
      start_runtime(reflection_configuration())
      replacement = replacement_configuration("new")
      assert :ok = Runtime.replace(self(), replacement)
      assert Runtime.snapshot(self()) == replacement
    end

    test "and package-owned definitions remain active" do
      start_runtime(reflection_configuration())
      assert :ok = Runtime.replace(self(), replacement_configuration("new"))
      assert Runtime.destination!(self(), "personal").name == "personal"
      assert Runtime.lens!(self(), "personal-chat").name == "personal-chat"
    end

    test "and another owner's runtime remains unchanged" do
      owner =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      start_supervised!(
        {Runtime,
         owner: owner,
         configuration: reflection_configuration(),
         parse_chain_of_thought: fn _ -> {:ok, %Gralkor.Reflection.ChainOfThought{steps: []}} end},
        id: :other_runtime
      )

      start_runtime(reflection_configuration())

      assert :ok = Runtime.replace(self(), replacement_configuration("new"))
      assert Runtime.destination!(owner, "reviews").name == "reviews"
      send(owner, :stop)
    end

    test "and replacement returns only after the new snapshot is active" do
      start_runtime(reflection_configuration())
      replacement = replacement_configuration("new")

      assert :ok = Runtime.replace(self(), replacement)
      assert Runtime.destination!(self(), "new").name == "new"
    end
  end

  describe "if replacement configuration is invalid" do
    test "then replacement returns the validation error" do
      configuration = reflection_configuration()
      start_runtime(configuration)

      assert {:error, {:missing_collection, :lenses}} =
               Runtime.replace(self(), Map.delete(configuration, :lenses))
    end

    test "and the previously active snapshot remains unchanged" do
      configuration = reflection_configuration()
      start_runtime(configuration)

      assert {:error, {:missing_collection, :lenses}} =
               Runtime.replace(self(), Map.delete(configuration, :lenses))

      assert Runtime.snapshot(self()) == configuration
    end
  end

  describe "when search definitions are resolved from an active runtime > while no Destination names are supplied" do
    test "then every accessible Destination and every Lens an included writer names resolve from one snapshot" do
      configuration = %{reflection_configuration() | lenses: [lens_configuration()]}
      start_runtime(configuration)

      assert {lenses, destinations, []} =
               Runtime.resolve_search!(self(), ["lens:custom", "direct", "lens:*"], [], [])

      assert Enum.map(lenses, & &1.name) == ["custom"]

      assert Enum.map(destinations, & &1.name) == [
               "personal",
               "global",
               "reviews"
             ]
    end
  end

  describe "when search definitions are resolved from an active runtime > while Destination names and included Lens writers are supplied" do
    test "then those definitions resolve from one snapshot in first-selected order without duplicates" do
      configuration = %{reflection_configuration() | lenses: [lens_configuration()]}
      start_runtime(configuration)

      assert {lenses, destinations, []} =
               Runtime.resolve_search!(
                 self(),
                 ["lens:custom", "lens:custom"],
                 ["reviews", "global", "reviews"],
                 []
               )

      assert Enum.map(lenses, & &1.name) == ["custom"]
      assert Enum.map(destinations, & &1.name) == ["reviews", "global"]
    end
  end

  describe "when search definitions are resolved from an active runtime" do
    test "then later replacement does not mutate the returned definitions" do
      start_runtime(%{reflection_configuration() | lenses: [lens_configuration()]})

      {lenses, destinations, []} = Runtime.resolve_search!(self(), ["lens:custom"], [], [])

      replacement = %{
        replacement_configuration("new")
        | lenses: [%{lens_configuration() | destination: "new"}]
      }

      assert :ok = Runtime.replace(self(), replacement)

      assert [%Gralkor.Lens{name: "custom", destination: %{name: "reviews"}}] = lenses

      assert Enum.map(destinations, & &1.name) == [
               "personal",
               "global",
               "reviews"
             ]

      assert {[%Gralkor.Lens{destination: %{name: "new"}}], current_destinations, []} =
               Runtime.resolve_search!(self(), ["lens:custom"], [], [])

      assert Enum.map(current_destinations, & &1.name) == [
               "personal",
               "global",
               "new"
             ]
    end
  end

  describe "when search definitions are resolved from an active runtime > while excluded Lens writers are supplied" do
    test "then the Lens definitions the excluded writers name resolve from the same snapshot without duplicates" do
      configuration = %{reflection_configuration() | lenses: [lens_configuration()]}
      start_runtime(configuration)

      assert {[], destinations, excluded} =
               Runtime.resolve_search!(self(), [], ["reviews"], [
                 "lens:custom",
                 "lens:personal-chat",
                 "unknown",
                 "lens:custom"
               ])

      assert [%Gralkor.Lens{name: "custom", destination: %{name: "reviews"}}, personal_chat] =
               excluded

      assert personal_chat.name == "personal-chat"
      assert Enum.map(destinations, & &1.name) == ["reviews"]
    end
  end

  describe "when search definitions are resolved from an active runtime > if any Destination or Lens that a Destination name or an included or excluded writer names is unknown" do
    test "then resolution fails without returning a partial result" do
      start_runtime(%{reflection_configuration() | lenses: [lens_configuration()]})

      assert_raise ArgumentError, ~r/unknown_definition, :destinations, "missing"/, fn ->
        Runtime.resolve_search!(self(), [], ["reviews", "missing"], [])
      end

      assert_raise ArgumentError, ~r/invalid included writer "lens:missing"/, fn ->
        Runtime.resolve_search!(self(), ["lens:custom", "lens:missing"], ["reviews"], [])
      end

      assert_raise ArgumentError, ~r/invalid excluded writer "lens:missing"/, fn ->
        Runtime.resolve_search!(self(), [], ["reviews"], ["lens:custom", "lens:missing"])
      end
    end
  end

  describe "when a runtime-targeted call receives a live owning AgentServer PID" do
    test "then the runtime registered for that owner receives the call" do
      start_runtime(reflection_configuration())

      assert Runtime.ensure_available!(self()) == self()
      assert Runtime.destination!(self(), "reviews").name == "reviews"
    end
  end

  describe "when a runtime-targeted call receives a live owning AgentServer PID > while runtime registration is not yet visible" do
    test "then target lookup synchronizes once with the owner before deciding availability" do
      owner = start_supervised!({RuntimeSyncOwner, self()})

      assert_raise ArgumentError, ~r/runtime unavailable for owning AgentServer/, fn ->
        Runtime.ensure_available!(owner)
      end

      assert_receive {:state_sync, ^owner}
      refute_receive {:state_sync, ^owner}
    end
  end

  describe "if a runtime target is not an owning AgentServer PID" do
    test "then target lookup raises an argument error identifying the invalid target" do
      assert_raise ArgumentError, ~r/must be an owning AgentServer PID/, fn ->
        Runtime.ensure_available!(:not_a_pid)
      end
    end
  end

  describe "if no runtime is available after owner synchronization or the runtime call exits" do
    test "then target lookup raises an argument error identifying the unavailable runtime" do
      owner =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      assert_raise ArgumentError, ~r/runtime unavailable for owning AgentServer/, fn ->
        Runtime.destination!(owner, "reviews")
      end

      send(owner, :stop)
    end
  end

  describe "when a valid named Reflection submission is admitted" do
    test "then callback, invocation identifier, operator identifier, and Reflection existence are validated before work starts" do
      parent = self()

      start_runtime(reflection_configuration(),
        run_reflection: fn reflection, %{id: "valid", operator_id: "operator-one"}, _opts ->
          send(parent, {:producer, reflection.name})
          {:ok, Gralkor.Artefact.new("valid", %{})}
        end,
        deliver_artefact: fn _output, "review", "operator-one", _artefact -> :ok end
      )

      assert {:ok, "valid"} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("valid"),
                 fn result -> send(parent, {:callback, result}) end,
                 []
               )

      assert_receive {:producer, "review"}
      assert_receive {:callback, %{invocation_id: "valid", outcome: :delivered}}
    end

    test "and submission returns the invocation identifier without waiting for production" do
      parent = self()

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts ->
          send(parent, {:ran, self()})

          receive do
            :release -> {:ok, Gralkor.Artefact.new("admitted", %{})}
          end
        end,
        deliver_artefact: fn _output, _reflection, _operator, _artefact -> :ok end
      )

      assert {:ok, "admitted"} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("admitted"),
                 fn result -> send(parent, {:callback, result}) end,
                 []
               )

      assert_receive {:ran, worker}
      refute_receive {:callback, _}
      send(worker, :release)
      assert_receive {:callback, %{invocation_id: "admitted"}}
    end

    test "and the work retains the Reflection definition active at admission" do
      parent = self()

      start_runtime(reflection_configuration(),
        run_reflection: fn reflection, _invocation, _opts ->
          destination =
            reflection.outputs |> hd() |> Map.fetch!(:destination) |> Map.fetch!(:name)

          send(parent, {:reflection, destination, self()})

          receive do
            :release -> {:ok, Gralkor.Artefact.new("retained", %{})}
          end
        end,
        deliver_artefact: fn output, _reflection, _operator, _artefact ->
          send(parent, {:delivered_destination, output.destination.name})
          :ok
        end
      )

      assert {:ok, "retained"} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("retained"),
                 &send(parent, {:callback, &1}),
                 []
               )

      assert_receive {:reflection, "reviews", worker}
      assert :ok = Runtime.replace(self(), replacement_configuration("new"))
      send(worker, :release)
      assert_receive {:delivered_destination, "reviews"}
      assert_receive {:callback, %{outcome: :delivered}}
    end

    test "and later submission uses a subsequently installed definition" do
      parent = self()

      start_runtime(reflection_configuration(),
        run_reflection: fn reflection, _invocation, _opts ->
          destination =
            reflection.outputs |> hd() |> Map.fetch!(:destination) |> Map.fetch!(:name)

          send(parent, {:reflection, destination})
          {:error, :stop}
        end
      )

      assert :ok = Runtime.replace(self(), replacement_configuration("new"))

      assert {:ok, "later"} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("later"),
                 &send(parent, {:callback, &1}),
                 []
               )

      assert_receive {:reflection, "new"}
    end
  end

  describe "if the callback is invalid, an invocation or operator identifier is missing or blank, or the Reflection is unknown" do
    test "then submission returns the identified failure before production starts" do
      parent = self()

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, invocation, _opts ->
          send(parent, {:production_started, invocation})
          {:error, :unexpected_production}
        end
      )

      assert {:error, {:invalid_invocation_callback, :invalid}} =
               Runtime.submit_reflection(self(), "review", invocation("bad"), :invalid, [])

      assert {:error, {:invalid_operator_id, nil}} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 %{id: "missing-operator"},
                 fn _ -> :ok end,
                 []
               )

      assert {:error, {:invalid_operator_id, "  "}} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 %{id: "blank-operator", operator_id: "  "},
                 fn _ -> :ok end,
                 []
               )

      assert {:error, {:invalid_invocation_id, "  "}} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 %{id: "  ", operator_id: "operator-one"},
                 fn _ -> :ok end,
                 []
               )

      assert {:error, {:invalid_invocation_id, nil}} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 %{operator_id: "operator-one"},
                 fn _ -> :ok end,
                 []
               )

      assert {:error, {:unknown_definition, :reflections, "missing"}} =
               Runtime.submit_reflection(
                 self(),
                 "missing",
                 invocation("unknown"),
                 fn _ -> :ok end,
                 []
               )

      refute_receive {:production_started, _}
    end
  end

  describe "if submission options include anything other than inference, tool executor, tools, or tool context" do
    test "then submission returns the unsupported options before production starts" do
      parent = self()

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, invocation, _opts ->
          send(parent, {:production_started, invocation})
          {:error, :unexpected_production}
        end
      )

      assert {:error, {:unsupported_reflection_options, [:artefact_id, :retry_deadline_ms]}} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("unsupported-options"),
                 fn _ -> :ok end,
                 inference: fn _request -> {:error, :unused} end,
                 tool_executor: fn _call, _context -> {:error, :unused} end,
                 tools: [],
                 tool_context: %{},
                 artefact_id: "consumer-chosen",
                 retry_deadline_ms: 1
               )

      refute_receive {:production_started, _}
    end
  end

  describe "when Reflection production and Destination delivery succeed" do
    test "then the artefact is written once through the declared Destination output" do
      test_pid = self()
      artefact = Gralkor.Artefact.new("success", %{})

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts -> {:ok, artefact} end,
        deliver_artefact: fn output, "review", "operator-one", ^artefact ->
          send(test_pid, {:delivered, output.destination.name})
          :ok
        end
      )

      assert {:ok, "success-invocation"} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("success-invocation"),
                 &send(test_pid, {:reflection_callback, &1}),
                 []
               )

      assert_receive {:delivered, "reviews"}

      assert_receive {:reflection_callback,
                      %{
                        invocation_id: "success-invocation",
                        artefact: ^artefact,
                        outcome: :delivered
                      }}

      refute_receive {:delivered, _}
    end

    test "and the callback receives the invocation identifier, artefact, and delivered outcome" do
      test_pid = self()
      artefact = Gralkor.Artefact.new("success", %{})

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts -> {:ok, artefact} end,
        deliver_artefact: fn _output, _reflection, _operator, ^artefact -> :ok end
      )

      assert {:ok, "success-callback"} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("success-callback"),
                 &send(test_pid, {:reflection_callback, &1}),
                 []
               )

      assert_receive {:reflection_callback,
                      %{
                        invocation_id: "success-callback",
                        artefact: ^artefact,
                        outcome: :delivered
                      }}
    end
  end

  describe "when Reflection production and Destination delivery succeed > while the invocation carries a reference time" do
    test "then delivery supplies that reference time with the artefact" do
      test_pid = self()
      artefact = Gralkor.Artefact.new("told-of", %{})
      told_of = ~U[2025-11-10 18:32:05Z]

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts -> {:ok, artefact} end,
        deliver_artefact: fn output, "review", "operator-one", ^artefact, opts ->
          send(test_pid, {:delivered, output.destination.name, opts})
          :ok
        end
      )

      for invocation <- [
            Map.put(invocation("told-of-atom"), :reference_time, told_of),
            Map.put(invocation("told-of-string"), "reference_time", told_of)
          ] do
        assert {:ok, _} =
                 Runtime.submit_reflection(
                   self(),
                   "review",
                   invocation,
                   &send(test_pid, {:reflection_callback, &1}),
                   []
                 )

        assert_receive {:delivered, "reviews", [reference_time: ^told_of]}
        assert_receive {:reflection_callback, %{outcome: :delivered}}
      end
    end
  end

  describe "when Reflection production and Destination delivery succeed > while the invocation carries no reference time" do
    test "then delivery supplies no reference time" do
      test_pid = self()
      artefact = Gralkor.Artefact.new("untimed", %{})

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts -> {:ok, artefact} end,
        deliver_artefact: fn _output, "review", "operator-one", ^artefact, opts ->
          send(test_pid, {:delivered, opts})
          :ok
        end
      )

      for invocation <- [
            invocation("untimed"),
            Map.put(invocation("explicitly-untimed"), :reference_time, nil)
          ] do
        assert {:ok, _} =
                 Runtime.submit_reflection(
                   self(),
                   "review",
                   invocation,
                   &send(test_pid, {:reflection_callback, &1}),
                   []
                 )

        assert_receive {:delivered, []}
        assert_receive {:reflection_callback, %{outcome: :delivered}}
      end
    end
  end

  describe "if an invocation carries a reference time that is not a date and time with a time zone" do
    test "then submission raises an argument error naming the reference time and its rejected value" do
      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts -> {:error, :unexpected_production} end
      )

      for value <- ["2025-11-10T18:32:00Z", ~N[2025-11-10 18:32:00], ~D[2025-11-10]] do
        error =
          assert_raise ArgumentError, fn ->
            Runtime.submit_reflection(
              self(),
              "review",
              Map.put(invocation("bad-time"), :reference_time, value),
              fn _ -> :ok end,
              []
            )
          end

        assert error.message =~ "reference_time"
        assert error.message =~ inspect(value)
      end
    end

    test "and no production starts" do
      parent = self()

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts ->
          send(parent, :production_started)
          {:error, :unexpected_production}
        end
      )

      assert_raise ArgumentError, fn ->
        Runtime.submit_reflection(
          self(),
          "review",
          Map.put(invocation("bad-time"), "reference_time", "yesterday"),
          fn _ -> :ok end,
          []
        )
      end

      refute_receive :production_started
    end
  end

  describe "if an invocation carries a reference time and the configured Destination storage implements only the four-argument put" do
    setup :configure_four_argument_storage

    test "then submission returns an error naming the reference time and that storage" do
      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts -> {:error, :unexpected_production} end
      )

      assert {:error, {:reference_time_unsupported, JidoGralkor.RuntimeTest.FourArgumentStorage}} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 Map.put(invocation("timed"), :reference_time, ~U[2025-11-10 18:32:05Z]),
                 fn _ -> :ok end,
                 []
               )
    end

    test "and no production starts" do
      parent = self()

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts ->
          send(parent, :production_started)
          {:error, :unexpected_production}
        end
      )

      assert {:error, _} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 Map.put(invocation("timed"), "reference_time", ~U[2025-11-10 18:32:05Z]),
                 fn _ -> :ok end,
                 []
               )

      refute_receive :production_started
    end
  end

  describe "if an invocation carries a reference time and the configured Destination storage implements only the four-argument put > while the invocation carries no reference time" do
    setup :configure_four_argument_storage

    test "then submission is admitted" do
      parent = self()

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts ->
          send(parent, :production_started)
          {:error, :unexpected_production}
        end
      )

      assert {:ok, "untimed"} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("untimed"),
                 fn _ -> :ok end,
                 []
               )

      assert_receive :production_started
    end
  end

  describe "if Reflection production fails without a retryable server or non-retryable client status" do
    test "then no Destination output is attempted and the callback receives the production failure" do
      test_pid = self()

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts -> {:error, :bad_output} end,
        deliver_artefact: fn _output, _reflection, _operator, _artefact ->
          send(test_pid, :unexpected_delivery)
          :ok
        end
      )

      assert {:ok, _} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("production-failure"),
                 &send(test_pid, {:reflection_callback, &1}),
                 []
               )

      assert_receive {:reflection_callback, %{outcome: {:production_failed, :bad_output}}}
      refute_receive :unexpected_delivery
    end
  end

  describe "if Reflection production reports a non-retryable client failure" do
    test "then it is not retried or delivered and the callback receives immediate production abandonment" do
      parent = self()
      put_retry_timing(sleep: fn delay -> send(parent, {:unexpected_sleep, delay}) end)

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts ->
          send(parent, :production_attempt)
          {:error, %{status: 400, reason: :invalid}}
        end,
        deliver_artefact: fn _output, _reflection, _operator, _artefact ->
          send(parent, :unexpected_delivery)
          :ok
        end
      )

      assert {:ok, _} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("production-client"),
                 &send(parent, {:callback, &1}),
                 []
               )

      assert_receive :production_attempt

      assert_receive {:callback,
                      %{outcome: {:abandoned, %{stage: :production, reason: %{status: 400}}}}}

      refute_receive :production_attempt
      refute_receive {:unexpected_sleep, _}
      refute_receive :unexpected_delivery
    end
  end

  describe "if Reflection production reports a retryable server failure" do
    test "then production retries with exponential backoff" do
      parent = self()
      attempts = start_supervised!({Agent, fn -> 0 end}, id: :production_attempts)
      sleeps = start_supervised!({Agent, fn -> [] end}, id: :production_sleeps)
      put_retry_timing(sleep: fn delay -> Agent.update(sleeps, &[delay | &1]) end)

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts ->
          attempt = Agent.get_and_update(attempts, fn n -> {n + 1, n + 1} end)

          if attempt <= 2,
            do: {:error, %{status: 503}},
            else: {:ok, Gralkor.Artefact.new("retry", %{})}
        end,
        deliver_artefact: fn _output, _reflection, _operator, _artefact -> :ok end
      )

      assert {:ok, _} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("retry-success"),
                 fn result -> send(parent, {:callback, result}) end,
                 []
               )

      assert_receive {:callback, %{outcome: :delivered}}
      assert Agent.get(attempts, & &1) == 3
      assert Agent.get(sleeps, &Enum.reverse/1) == [1_000, 2_000]
    end
  end

  describe "if Reflection production reports a retryable server failure > while a retry succeeds before twenty-four hours" do
    test "then delivery proceeds and the callback receives the terminal outcome" do
      parent = self()
      attempts = start_supervised!({Agent, fn -> 0 end})
      put_retry_timing(sleep: fn _ -> :ok end)

      start_runtime(reflection_configuration(),
        run_reflection: fn _r, _i, _o ->
          attempt = Agent.get_and_update(attempts, fn n -> {n + 1, n + 1} end)

          if attempt == 1,
            do: {:error, %{status: 503}},
            else: {:ok, Gralkor.Artefact.new("terminal", %{})}
        end,
        deliver_artefact: fn _o, _r, _op, artefact ->
          send(parent, {:delivered, artefact})
          :ok
        end
      )

      assert {:ok, _} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("retry-terminal"),
                 &send(parent, {:callback, &1}),
                 []
               )

      assert_receive {:delivered, %Gralkor.Artefact{id: "terminal"}}
      assert_receive {:callback, %{outcome: :delivered}}
      assert Agent.get(attempts, & &1) == 2
    end
  end

  describe "if Reflection production reports a retryable server failure > while no retry succeeds within twenty-four hours" do
    test "then production is abandoned without another attempt and the callback receives abandonment" do
      parent = self()
      clock = start_supervised!({Agent, fn -> 0 end})

      put_retry_timing(
        clock: fn -> Agent.get(clock, & &1) end,
        sleep: fn _delay -> Agent.update(clock, &(&1 + 86_400_000)) end
      )

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts ->
          send(parent, :production_attempt)
          {:error, %{status: 503}}
        end
      )

      assert {:ok, _} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("production-deadline"),
                 &send(parent, {:callback, &1}),
                 []
               )

      assert_receive :production_attempt
      assert_receive {:callback, %{outcome: {:abandoned, %{stage: :production}}}}
      refute_receive :production_attempt
    end
  end

  describe "if Destination delivery reports a non-retryable client failure" do
    test "then no retry or error artefact is written and the callback receives abandonment with the produced artefact" do
      test_pid = self()
      artefact = Gralkor.Artefact.new("client-failure", %{})

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts -> {:ok, artefact} end,
        deliver_artefact: fn _output, _reflection, _operator, ^artefact ->
          send(test_pid, :delivery_attempt)
          {:error, %{status: 400, reason: :invalid}}
        end
      )

      assert {:ok, _} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("client-failure"),
                 &send(test_pid, {:reflection_callback, &1}),
                 []
               )

      assert_receive :delivery_attempt

      assert_receive {:reflection_callback,
                      %{artefact: ^artefact, outcome: {:abandoned, %{stage: :delivery}}}}

      refute_receive :delivery_attempt
    end
  end

  describe "if Destination delivery fails without a status" do
    test "then delivery is not retried" do
      test_pid = self()
      artefact = Gralkor.Artefact.new("statusless-failure", %{})
      put_retry_timing(sleep: fn delay -> send(test_pid, {:unexpected_sleep, delay}) end)

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts -> {:ok, artefact} end,
        deliver_artefact: fn _output, _reflection, _operator, ^artefact ->
          send(test_pid, :delivery_attempt)
          {:error, :connection_closed}
        end
      )

      assert {:ok, _} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("statusless-retry"),
                 &send(test_pid, {:reflection_callback, &1}),
                 []
               )

      assert_receive :delivery_attempt
      assert_receive {:reflection_callback, _}
      refute_receive :delivery_attempt
      refute_receive {:unexpected_sleep, _}
    end

    test "and the callback receives abandonment with the produced artefact" do
      test_pid = self()
      artefact = Gralkor.Artefact.new("statusless-failure", %{})

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts -> {:ok, artefact} end,
        deliver_artefact: fn _output, _reflection, _operator, ^artefact ->
          {:error, :connection_closed}
        end
      )

      assert {:ok, "statusless-callback"} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("statusless-callback"),
                 &send(test_pid, {:reflection_callback, &1}),
                 []
               )

      assert_receive {:reflection_callback,
                      %{
                        invocation_id: "statusless-callback",
                        artefact: ^artefact,
                        outcome: {:abandoned, %{stage: :delivery, reason: :connection_closed}}
                      }}
    end
  end

  describe "if Destination delivery reports a retryable server failure" do
    test "then delivery retries the same artefact with exponential backoff" do
      parent = self()
      attempts = start_supervised!({Agent, fn -> 0 end})
      sleeps = start_supervised!({Agent, fn -> [] end}, id: :delivery_retry_sleeps)
      artefact = Gralkor.Artefact.new("delivery-retry", %{})
      put_retry_timing(sleep: fn delay -> Agent.update(sleeps, &[delay | &1]) end)

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts -> {:ok, artefact} end,
        deliver_artefact: fn _output, _reflection, _operator, ^artefact ->
          attempt = Agent.get_and_update(attempts, fn n -> {n + 1, n + 1} end)
          if attempt <= 2, do: {:error, %{status: 503}}, else: :ok
        end
      )

      assert {:ok, _} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("delivery-retry"),
                 &send(parent, {:callback, &1}),
                 []
               )

      assert_receive {:callback, %{artefact: ^artefact, outcome: :delivered}}
      assert Agent.get(attempts, & &1) == 3
      assert Agent.get(sleeps, &Enum.reverse/1) == [1_000, 2_000]
    end

    test "and every retry supplies the same reference time as the first delivery" do
      parent = self()
      attempts = start_supervised!({Agent, fn -> 0 end})
      artefact = Gralkor.Artefact.new("timed-delivery-retry", %{})
      told_of = ~U[2025-11-10 18:32:05Z]
      put_retry_timing(sleep: fn _delay -> :ok end)

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts -> {:ok, artefact} end,
        deliver_artefact: fn _output, _reflection, _operator, ^artefact, opts ->
          send(parent, {:delivery_opts, opts})
          attempt = Agent.get_and_update(attempts, fn n -> {n + 1, n + 1} end)
          if attempt <= 2, do: {:error, %{status: 503}}, else: :ok
        end
      )

      assert {:ok, _} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 Map.put(invocation("timed-delivery-retry"), :reference_time, told_of),
                 &send(parent, {:callback, &1}),
                 []
               )

      assert_receive {:callback, %{artefact: ^artefact, outcome: :delivered}}

      for _attempt <- 1..3 do
        assert_received {:delivery_opts, [reference_time: ^told_of]}
      end
    end
  end

  describe "if Destination delivery reports a retryable server failure > while a retry succeeds before twenty-four hours" do
    test "then the callback receives the delivered outcome" do
      parent = self()
      artefact = Gralkor.Artefact.new("terminal", %{})
      attempts = start_supervised!({Agent, fn -> 0 end})
      put_retry_timing(sleep: fn _ -> :ok end)

      start_runtime(reflection_configuration(),
        run_reflection: fn _r, _i, _o -> {:ok, artefact} end,
        deliver_artefact: fn _o, _r, _op, ^artefact ->
          attempt = Agent.get_and_update(attempts, fn n -> {n + 1, n + 1} end)
          send(parent, {:delivery_attempt, attempt})
          if attempt == 1, do: {:error, %{status: 503}}, else: :ok
        end
      )

      assert {:ok, _} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("delivery-terminal"),
                 &send(parent, {:callback, &1}),
                 []
               )

      assert_receive {:delivery_attempt, 1}
      assert_receive {:delivery_attempt, 2}
      assert_receive {:callback, %{artefact: ^artefact, outcome: :delivered}}
    end
  end

  describe "if Destination delivery reports a retryable server failure > while no retry succeeds within twenty-four hours" do
    test "then delivery is abandoned without another attempt and the callback receives the artefact and abandonment" do
      clock = start_supervised!({Agent, fn -> 0 end})
      test_pid = self()
      artefact = Gralkor.Artefact.new("deadline-artefact", %{"summary" => "complete"})

      put_retry_timing(
        clock: fn -> Agent.get(clock, & &1) end,
        sleep: fn _delay -> Agent.update(clock, &(&1 + 86_400_000)) end
      )

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, _invocation, _opts -> {:ok, artefact} end,
        deliver_artefact: fn _output, _reflection, _operator, delivered ->
          send(test_pid, {:delivery_attempt, delivered})
          {:error, %{status: 503, reason: :unavailable}}
        end
      )

      assert {:ok, "deadline-invocation"} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("deadline-invocation"),
                 &send(test_pid, {:reflection_callback, &1}),
                 []
               )

      assert_receive {:delivery_attempt, ^artefact}

      assert_receive {:reflection_callback,
                      %{
                        invocation_id: "deadline-invocation",
                        artefact: ^artefact,
                        outcome:
                          {:abandoned,
                           %{stage: :delivery, reason: %{status: 503, reason: :unavailable}}}
                      }}

      refute_receive {:delivery_attempt, _}
    end
  end

  describe "when independently submitted Reflection invocations run" do
    test "then each invocation progresses without waiting for another invocation" do
      parent = self()

      start_runtime(reflection_configuration(),
        run_reflection: fn _reflection, invocation, _opts ->
          case invocation.id do
            "one" ->
              send(parent, {:blocked, self()})

              receive do
                :release -> {:ok, Gralkor.Artefact.new(invocation.id, %{})}
              end

            "two" ->
              send(parent, :second_started)
              {:ok, Gralkor.Artefact.new(invocation.id, %{})}
          end
        end,
        deliver_artefact: fn _output, _reflection, _operator, _artefact -> :ok end
      )

      assert {:ok, "one"} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("one"),
                 &send(parent, {:callback, &1}),
                 []
               )

      assert {:ok, "two"} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("two"),
                 &send(parent, {:callback, &1}),
                 []
               )

      assert_receive {:blocked, first_worker}
      assert_receive :second_started
      assert_receive {:callback, %{invocation_id: "two"}}
      refute_receive {:callback, %{invocation_id: "one"}}
      send(first_worker, :release)
      assert_receive {:callback, %{invocation_id: "one"}}
    end
  end

  describe "when the owning runtime terminates during unfinished Reflection work" do
    test "then the unfinished work terminates with that runtime" do
      test_pid = self()
      start_runtime(reflection_configuration(), run_reflection: blocking_reflection(test_pid))
      runtime = :global.whereis_name({Runtime, self()})

      assert {:ok, _} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("cancelled"),
                 &send(test_pid, {:reflection_callback, &1}),
                 []
               )

      assert_receive {:work_started, worker}
      monitor_ref = Process.monitor(worker)
      Process.exit(runtime, :kill)
      assert_receive {:DOWN, ^monitor_ref, :process, ^worker, _reason}
    end

    test "and its invocation callback is not invoked" do
      test_pid = self()
      start_runtime(reflection_configuration(), run_reflection: blocking_reflection(test_pid))
      runtime = :global.whereis_name({Runtime, self()})

      assert {:ok, _} =
               Runtime.submit_reflection(
                 self(),
                 "review",
                 invocation("cancelled-callback"),
                 &send(test_pid, {:reflection_callback, &1}),
                 []
               )

      assert_receive {:work_started, worker}
      monitor_ref = Process.monitor(worker)
      Process.exit(runtime, :kill)
      assert_receive {:DOWN, ^monitor_ref, :process, ^worker, _reason}
      refute_receive {:reflection_callback, _}, 100
    end
  end

  defp blocking_reflection(test_pid) do
    fn _reflection, _invocation, _opts ->
      send(test_pid, {:work_started, self()})

      receive do
        :never -> {:ok, Gralkor.Artefact.new("never", %{})}
      end
    end
  end

  defp releasable_reflection(test_pid) do
    fn _reflection, _invocation, _opts ->
      send(test_pid, {:work_started, self()})

      receive do
        :release -> {:ok, Gralkor.Artefact.new("released", %{})}
      end
    end
  end

  defp start_runtime(configuration, seams \\ []) do
    start_supervised!(
      {Runtime,
       [
         owner: self(),
         configuration: configuration,
         parse_chain_of_thought: fn _configuration ->
           {:ok, %Gralkor.Reflection.ChainOfThought{steps: []}}
         end
       ] ++ seams}
    )
  end

  defp start_owner do
    spawn(fn ->
      receive do
        {:stop, reason} -> exit(reason)
      end
    end)
  end

  defp start_owned_runtime(owner, opts) do
    {reason, seams} = Keyword.pop!(opts, :reason)

    start_supervised!(
      {Runtime,
       [
         owner: owner,
         configuration: reflection_configuration(),
         parse_chain_of_thought: fn _configuration ->
           {:ok, %Gralkor.Reflection.ChainOfThought{steps: []}}
         end
       ] ++ seams},
      id: {:owned_runtime, reason}
    )
  end

  defmodule FourArgumentStorage do
    def put_artefact(_output, _reflection_name, _operator_id, _artefact), do: :ok
  end

  defp configure_four_argument_storage(_context) do
    previous = Application.get_env(:jido_gralkor, :destination_storage)
    Application.put_env(:jido_gralkor, :destination_storage, FourArgumentStorage)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:jido_gralkor, :destination_storage, previous),
        else: Application.delete_env(:jido_gralkor, :destination_storage)
    end)

    :ok
  end

  defp put_retry_timing(timing) do
    previous = %{
      reflection_retry_clock: Application.get_env(:jido_gralkor, :reflection_retry_clock),
      reflection_retry_sleep: Application.get_env(:jido_gralkor, :reflection_retry_sleep)
    }

    if clock = Keyword.get(timing, :clock),
      do: Application.put_env(:jido_gralkor, :reflection_retry_clock, clock)

    if sleep = Keyword.get(timing, :sleep),
      do: Application.put_env(:jido_gralkor, :reflection_retry_sleep, sleep)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:jido_gralkor, key)
        {key, value} -> Application.put_env(:jido_gralkor, key, value)
      end)
    end)
  end

  defp reflection_configuration do
    %{
      destinations: [%{name: "reviews"}],
      lenses: [],
      reflections: [
        %{
          name: "review",
          outputs: [%{kind: :destination, destination: "reviews"}],
          chain_of_thought: %{
            steps: [
              %{
                label: "review",
                directions: "Review.",
                output: %{"summary" => "string"}
              }
            ]
          }
        }
      ]
    }
  end

  defp replacement_configuration(destination) do
    configuration = reflection_configuration()

    reflection =
      put_in(hd(configuration.reflections), [:outputs, Access.at(0), :destination], destination)

    %{
      configuration
      | destinations: [%{name: destination}],
        reflections: [reflection]
    }
  end

  defp lens_configuration do
    %{
      name: "custom",
      destination: "reviews",
      ingestion: Gralkor.Lens.Ingestion.Store
    }
  end

  defp invocation(id) do
    %{id: id, operator_id: "operator-one", invocation_context: %{}, representations: []}
  end
end

defmodule RuntimeSyncOwner do
  use GenServer

  def start_link(test_pid), do: GenServer.start_link(__MODULE__, test_pid)

  @impl GenServer
  def init(test_pid), do: {:ok, test_pid}

  @impl GenServer
  def handle_call(:get_state, _from, test_pid) do
    send(test_pid, {:state_sync, self()})
    {:reply, {:error, :not_registered}, test_pid}
  end
end
