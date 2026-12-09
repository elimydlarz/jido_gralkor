defmodule JidoGralkor.Runtime do
  @moduledoc false

  use GenServer, restart: :temporary

  alias Gralkor.Destination
  alias Gralkor.Destination.Storage, as: DestinationStorage
  alias Gralkor.Lens
  alias Gralkor.Reflection
  alias Gralkor.Reflection.ChainOfThought
  alias Gralkor.Reflection.Runner

  @reflection_retry_deadline_ms 86_400_000
  @maximum_reflection_backoff_ms 3_600_000
  @consumer_reflection_options [:inference, :tool_executor, :tools, :tool_context]
  @provenance_delimiters [" [lens: ", " [gralkor: "]

  def start_link(opts) do
    owner = Keyword.fetch!(opts, :owner)
    GenServer.start_link(__MODULE__, opts, name: via(owner))
  end

  def snapshot(owner) do
    call!(owner, :snapshot)
  end

  def replace(owner, configuration) do
    call!(owner, {:replace, configuration})
  end

  def destination!(owner, name), do: fetch_definition!(owner, :destinations, name)
  def lens!(owner, name), do: fetch_definition!(owner, :lenses, name)
  def reflection!(owner, name), do: fetch_definition!(owner, :reflections, name)

  def destinations(owner) do
    call!(owner, {:all, :destinations})
  end

  def lenses!(owner, names), do: fetch_definitions!(owner, :lenses, names)

  def resolve_search!(owner, writers, destination_names, excluded_writers) do
    lens_names = Gralkor.Client.writer_lens_names(writers)
    excluded_lens_names = Gralkor.Client.writer_lens_names(excluded_writers)
    Enum.each(lens_names, &reject_retired_selection!(:lenses, &1))
    Enum.each(excluded_lens_names, &reject_retired_selection!(:lenses, &1))
    Enum.each(destination_names, &reject_retired_selection!(:destinations, &1))

    case call!(
           owner,
           {:resolve_search, lens_names, destination_names, excluded_lens_names}
         ) do
      {:ok, resolved} ->
        resolved

      {:error, {:unknown_lens_writer, kind, writer}} ->
        raise ArgumentError,
              "invalid #{kind} writer #{inspect(writer)}: unknown Lens in this agent's runtime"

      {:error, reason} ->
        raise ArgumentError, inspect(reason)
    end
  end

  def ensure_available!(owner) do
    _runtime = runtime_pid!(owner)
    owner
  end

  def submit_reflection(owner, name, invocation, callback, opts) do
    Gralkor.Ingest.validate_reference_time!(field(invocation, :reference_time))
    call!(owner, {:submit_reflection, name, invocation, callback, opts})
  end

  def validate(configuration, opts \\ []) do
    with :ok <- validate_configuration(configuration),
         {:ok, _definitions} <- resolve_configuration(configuration, opts) do
      :ok
    end
  end

  @impl GenServer
  def init(opts) do
    configuration = Keyword.fetch!(opts, :configuration)
    validation_opts = validation_opts(opts)

    with :ok <- validate_configuration(configuration),
         {:ok, definitions} <- resolve_configuration(configuration, validation_opts) do
      owner = Keyword.fetch!(opts, :owner)
      owner_monitor = Process.monitor(owner)
      {:ok, reflection_supervisor} = Task.Supervisor.start_link()

      {:ok,
       %{
         owner: owner,
         owner_monitor: owner_monitor,
         configuration: configuration,
         definitions: definitions,
         validation_opts: validation_opts,
         reflection_supervisor: reflection_supervisor,
         run_reflection: Keyword.get(opts, :run_reflection, &Runner.run/3),
         deliver_artefact:
           Keyword.get(opts, :deliver_artefact, &DestinationStorage.put_artefact/5)
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl GenServer
  def handle_call(:snapshot, _from, state), do: {:reply, state.configuration, state}

  def handle_call({:replace, configuration}, _from, state) do
    validation_opts = state.validation_opts

    with :ok <- validate_configuration(configuration),
         {:ok, definitions} <- resolve_configuration(configuration, validation_opts) do
      {:reply, :ok,
       %{
         state
         | configuration: configuration,
           definitions: definitions,
           validation_opts: validation_opts
       }}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:fetch, collection, name}, _from, state) do
    reply =
      case get_in(state.definitions, [collection, name]) do
        nil -> {:error, {:unknown_definition, collection, name}}
        definition -> {:ok, definition}
      end

    {:reply, reply, state}
  end

  def handle_call({:fetch_many, collection, names}, _from, state) do
    {:reply, fetch_definitions(Map.fetch!(state.definitions, collection), collection, names),
     state}
  end

  def handle_call({:all, :destinations}, _from, state) do
    {:reply, state.definitions.destination_list, state}
  end

  def handle_call(
        {:resolve_search, lens_names, destination_names, excluded_lens_names},
        _from,
        state
      ) do
    reply =
      with {:ok, lenses} <- fetch_writer_lenses(state.definitions, :included, lens_names),
           {:ok, excluded_lenses} <-
             fetch_writer_lenses(state.definitions, :excluded, excluded_lens_names),
           {:ok, destinations} <-
             resolve_search_destinations(state.definitions, destination_names) do
        {:ok, {lenses, destinations, excluded_lenses}}
      end

    {:reply, reply, state}
  end

  def handle_call({:submit_reflection, name, invocation, callback, opts}, _from, state) do
    reply =
      with :ok <- validate_reflection_options(opts),
           :ok <- validate_invocation_callback(callback),
           {:ok, invocation_id} <- invocation_id(invocation),
           :ok <- validate_operator_id(invocation),
           {:ok, reflection} <- Map.fetch(state.definitions.reflections, name),
           :ok <- reference_time_deliverable(invocation, state),
           {:ok, _task} <-
             Task.Supervisor.start_child(state.reflection_supervisor, fn ->
               process_reflection(reflection, invocation, callback, opts, state)
             end) do
        {:ok, invocation_id}
      else
        :error -> {:error, {:unknown_definition, :reflections, name}}
        {:error, _reason} = error -> error
      end

    {:reply, reply, state}
  end

  @impl GenServer
  def handle_info(
        {:DOWN, monitor, :process, owner, _reason},
        %{owner_monitor: monitor, owner: owner} = state
      ) do
    {:stop, :shutdown, state}
  end

  defp validate_configuration(configuration) when is_map(configuration) do
    collections = [:destinations, :lenses, :reflections]
    unknown = Map.keys(configuration) -- collections

    if unknown != [] do
      {:error, {:unknown_configuration_fields, unknown}}
    else
      Enum.reduce_while(collections, :ok, fn collection, :ok ->
        case Map.fetch(configuration, collection) do
          {:ok, definitions} when is_list(definitions) ->
            {:cont, :ok}

          {:ok, invalid} ->
            {:halt, {:error, {:invalid_collection, collection, invalid}}}

          :error ->
            {:halt, {:error, {:missing_collection, collection}}}
        end
      end)
    end
  end

  defp validate_configuration(configuration),
    do: {:error, {:invalid_configuration, configuration}}

  defp resolve_configuration(configuration, opts) do
    parse_chain_of_thought =
      Keyword.get(opts, :parse_chain_of_thought, &ChainOfThought.from_config/1)

    with :ok <- validate_definition_fields(configuration),
         :ok <- validate_definition_names(configuration),
         :ok <- validate_reserved_names(configuration),
         :ok <- validate_retired_references(configuration),
         :ok <- validate_lens_shapes(configuration.lenses),
         :ok <- validate_reflection_shapes(configuration.reflections, parse_chain_of_thought),
         :ok <- validate_destination_references(configuration),
         :ok <- validate_reserved_entity_kinds(configuration) do
      destinations =
        Enum.map(Destination.packaged_names(), &%Destination{name: &1}) ++
          Enum.map(configuration.destinations, fn definition ->
            %Destination{name: field(definition, :name)}
          end)

      destination_index = Map.new(destinations, &{&1.name, &1})

      lenses =
        [
          %Lens{
            name: "personal-chat",
            destination: Map.fetch!(destination_index, "personal"),
            ontology: Gralkor.DefaultOntology,
            ingestion: Gralkor.Lens.Ingestion.Store
          }
        ] ++
          Enum.map(configuration.lenses, fn definition ->
            %Lens{
              name: field(definition, :name),
              destination: Map.fetch!(destination_index, field(definition, :destination)),
              ontology: ontology(definition),
              ingestion: field(definition, :ingestion)
            }
          end)

      reflections =
        Enum.map(
          configuration.reflections,
          fn definition ->
            {:ok, chain_of_thought} =
              parse_chain_of_thought.(field(definition, :chain_of_thought))

            outputs =
              Enum.map(field(definition, :outputs), fn output ->
                %{
                  kind: :destination,
                  destination: Map.fetch!(destination_index, field(output, :destination)),
                  ontology: ontology(output)
                }
              end)

            %Reflection{
              name: field(definition, :name),
              outputs: outputs,
              chain_of_thought: chain_of_thought
            }
          end
        )

      {:ok,
       %{
         destinations: Map.new(destinations, &{&1.name, &1}),
         destination_list: destinations,
         lenses: Map.new(lenses, &{&1.name, &1}),
         reflections: Map.new(reflections, &{&1.name, &1})
       }}
    end
  rescue
    error ->
      {:error, {:invalid_runtime_configuration, Exception.message(error)}}
  end

  defp validate_definition_fields(configuration) do
    allowed = %{
      destinations: [:name],
      lenses: [:name, :destination, :ingestion, :ontology],
      reflections: [:name, :outputs, :chain_of_thought]
    }

    Enum.reduce_while(allowed, :ok, fn {collection, fields}, :ok ->
      case Enum.find_value(Map.fetch!(configuration, collection), fn definition ->
             case definition_keys(definition) do
               {:ok, keys} ->
                 case Enum.reject(keys, &known_field?(&1, fields)) do
                   [] ->
                     nil

                   unknown ->
                     unknown_definition_fields(collection, field(definition, :name), unknown)
                 end

               :error ->
                 {:invalid_definition, collection, definition}
             end
           end) do
        nil -> {:cont, :ok}
        reason -> {:halt, {:error, reason}}
      end
    end)
  end

  defp unknown_definition_fields(:lenses, name, unknown) do
    if Enum.any?(unknown, &known_field?(&1, [:write])),
      do: {:removed_lens_write, name, Lens.removed_write_guidance()},
      else: {:unknown_definition_fields, :lenses, name, unknown}
  end

  defp unknown_definition_fields(collection, name, unknown),
    do: {:unknown_definition_fields, collection, name, unknown}

  defp definition_keys(definition) when is_map(definition), do: {:ok, Map.keys(definition)}

  defp definition_keys(definition) when is_list(definition) do
    if Keyword.keyword?(definition), do: {:ok, Keyword.keys(definition)}, else: :error
  end

  defp definition_keys(_definition), do: :error

  defp known_field?(key, fields) when is_atom(key), do: key in fields

  defp known_field?(key, fields) when is_binary(key),
    do: key in Enum.map(fields, &Atom.to_string/1)

  defp known_field?(_key, _fields), do: false

  defp validate_reserved_names(configuration) do
    packaged = %{
      destinations: Destination.packaged_names(),
      lenses: ["personal-chat", "global"]
    }

    Enum.reduce_while(packaged, :ok, fn {collection, reserved}, :ok ->
      case Enum.find(Map.fetch!(configuration, collection), &(field(&1, :name) in reserved)) do
        nil ->
          {:cont, :ok}

        definition ->
          {:halt, {:error, {:reserved_definition_name, collection, field(definition, :name)}}}
      end
    end)
  end

  defp validate_definition_names(configuration) do
    Enum.reduce_while([:destinations, :lenses, :reflections], :ok, fn collection, :ok ->
      names = Enum.map(Map.fetch!(configuration, collection), &field(&1, :name))

      reserved_destination =
        if collection == :destinations,
          do:
            Enum.find(
              names,
              &(is_binary(&1) and String.starts_with?(&1, ["personal/", "operator/"]))
            )

      reserved_provenance =
        if collection in [:lenses, :reflections],
          do:
            Enum.find_value(names, fn
              name when is_binary(name) ->
                case Enum.find(@provenance_delimiters, &String.contains?(name, &1)) do
                  nil -> nil
                  delimiter -> {name, delimiter}
                end

              _name ->
                nil
            end)

      blank_index = Enum.find_index(names, &(not non_blank?(&1)))

      cond do
        is_integer(blank_index) ->
          {:halt, {:error, {:blank_definition_name, collection, Enum.at(names, blank_index)}}}

        duplicate = duplicate(names) ->
          {:halt, {:error, {:duplicate_definition_name, collection, duplicate}}}

        reserved_destination ->
          {:halt, {:error, {:reserved_destination_namespace, reserved_destination}}}

        collection == :lenses and Enum.any?(names, &(&1 in ["default", "operator"])) ->
          {:halt,
           {:error,
            {:retired_definition_name, :lenses,
             Enum.find(names, &(&1 in ["default", "operator"])), "personal-chat"}}}

        collection == :destinations and "operator" in names ->
          {:halt, {:error, {:retired_definition_name, :destinations, "operator", "personal"}}}

        reserved_provenance ->
          {name, delimiter} = reserved_provenance
          {:halt, {:error, {:reserved_provenance_syntax, collection, name, delimiter}}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp validate_lens_shapes(lenses) do
    Enum.reduce_while(lenses, :ok, fn definition, :ok ->
      name = field(definition, :name)

      ingestion = field(definition, :ingestion)
      ontology = ontology(definition)

      cond do
        not valid_ingestion?(ingestion) ->
          {:halt, {:error, {:invalid_lens_ingestion, name, ingestion}}}

        not valid_ontology?(ontology) ->
          {:halt, {:error, {:invalid_lens_ontology, name, ontology}}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp valid_ingestion?(ingestion),
    do:
      is_atom(ingestion) and Code.ensure_loaded?(ingestion) and
        function_exported?(ingestion, :ingest, 2)

  defp valid_ontology?(ontology),
    do:
      is_atom(ontology) and Code.ensure_loaded?(ontology) and
        function_exported?(ontology, :__ontology__, 0)

  defp validate_reflection_shapes(
         reflections,
         parse_chain_of_thought
       ) do
    Enum.reduce_while(reflections, :ok, fn definition, :ok ->
      case validate_reflection_shape(definition, parse_chain_of_thought) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp validate_reflection_shape(definition, parse_chain_of_thought) do
    name = field(definition, :name)
    outputs = field(definition, :outputs)

    with :ok <- validate_reflection_outputs(name, outputs),
         {:ok, _chain_of_thought} <-
           validate_chain_of_thought(name, definition, parse_chain_of_thought) do
      :ok
    end
  end

  defp validate_reflection_outputs(name, outputs) when not is_list(outputs),
    do: {:error, {:invalid_reflection_outputs, name, outputs}}

  defp validate_reflection_outputs(name, outputs) do
    unknown_fields =
      Enum.find_value(outputs, fn output ->
        case definition_keys(output) do
          {:ok, keys} ->
            case Enum.reject(keys, &known_field?(&1, [:kind, :destination, :ontology])) do
              [] -> nil
              unknown -> unknown
            end

          :error ->
            :invalid_output
        end
      end)

    destinations = Enum.filter(outputs, &(field(&1, :kind) == :destination))
    unsupported = Enum.find(outputs, &(field(&1, :kind) != :destination))
    output = List.first(destinations)
    destination = field(output, :destination)
    ontology = ontology(output)

    cond do
      unknown_fields == :invalid_output ->
        {:error, {:invalid_reflection_output, name}}

      is_list(unknown_fields) ->
        {:error, {:unknown_reflection_output_fields, name, unknown_fields}}

      unsupported ->
        {:error, {:unsupported_reflection_output, name, field(unsupported, :kind)}}

      destinations == [] ->
        {:error, {:missing_destination_output, name}}

      length(destinations) > 1 ->
        {:error, {:duplicate_destination_output, name}}

      not non_blank?(destination) ->
        {:error, {:missing_reflection_destination, name, destination}}

      not valid_ontology?(ontology) ->
        {:error, {:invalid_reflection_ontology, name, ontology}}

      true ->
        :ok
    end
  end

  defp validate_chain_of_thought(name, definition, parse_chain_of_thought) do
    configuration = field(definition, :chain_of_thought)

    cond do
      is_nil(configuration) ->
        {:error, {:missing_chain_of_thought, name}}

      not definition_shape?(configuration) ->
        {:error, {:invalid_chain_of_thought, name, configuration}}

      unknown = unknown_fields(configuration, [:steps]) ->
        {:error, {:unknown_chain_of_thought_fields, name, unknown}}

      nested = unknown_step_fields(configuration) ->
        {label, fields} = nested
        {:error, {:unknown_chain_of_thought_step_fields, name, label, fields}}

      true ->
        case parse_chain_of_thought.(configuration) do
          {:ok, chain_of_thought} -> {:ok, chain_of_thought}
          {:error, reason} -> {:error, {:invalid_chain_of_thought, name, reason}}
        end
    end
  end

  defp definition_shape?(value) when is_map(value), do: true
  defp definition_shape?(value) when is_list(value), do: Keyword.keyword?(value)
  defp definition_shape?(_value), do: false

  defp unknown_fields(definition, allowed) do
    case definition_keys(definition) do
      {:ok, keys} ->
        case Enum.reject(keys, &known_field?(&1, allowed)) do
          [] -> nil
          unknown -> unknown
        end

      :error ->
        nil
    end
  end

  defp unknown_step_fields(configuration) do
    case field(configuration, :steps) do
      steps when is_list(steps) ->
        Enum.find_value(steps, fn step ->
          if definition_shape?(step) do
            case unknown_fields(step, [:label, :directions, :output]) do
              nil -> nil
              fields -> {field(step, :label), fields}
            end
          end
        end)

      _ ->
        nil
    end
  end

  defp validate_retired_references(configuration) do
    references =
      Enum.map(configuration.lenses, &field(&1, :destination)) ++
        Enum.flat_map(configuration.reflections, fn reflection ->
          case field(reflection, :outputs) do
            outputs when is_list(outputs) -> Enum.map(outputs, &field(&1, :destination))
            _ -> []
          end
        end)

    if "operator" in references,
      do: {:error, {:retired_definition_name, :destinations, "operator", "personal"}},
      else: :ok
  end

  defp validate_destination_references(configuration) do
    destination_names =
      MapSet.new(
        Destination.packaged_names() ++ Enum.map(configuration.destinations, &field(&1, :name))
      )

    with :ok <- validate_lens_destinations(configuration.lenses, destination_names) do
      validate_reflection_destinations(configuration.reflections, destination_names)
    end
  end

  defp validate_lens_destinations(lenses, destination_names) do
    case Enum.find(lenses, fn definition ->
           not MapSet.member?(destination_names, field(definition, :destination))
         end) do
      nil ->
        :ok

      definition ->
        {:error,
         {:unknown_destination, :lenses, field(definition, :name),
          field(definition, :destination)}}
    end
  end

  defp validate_reflection_destinations(reflections, destination_names) do
    Enum.reduce_while(reflections, :ok, fn reflection, :ok ->
      outputs = field(reflection, :outputs)

      missing =
        if is_list(outputs) do
          Enum.find(outputs, fn output ->
            field(output, :kind) == :destination and
              not MapSet.member?(destination_names, field(output, :destination))
          end)
        end

      if missing do
        {:halt,
         {:error,
          {:unknown_destination, :reflections, field(reflection, :name),
           field(missing, :destination)}}}
      else
        {:cont, :ok}
      end
    end)
  end

  defp validate_reserved_entity_kinds(configuration) do
    lens_ontologies =
      Enum.map(configuration.lenses, &ontology/1)

    reflection_ontologies =
      Enum.flat_map(configuration.reflections, fn reflection ->
        case field(reflection, :outputs) do
          outputs when is_list(outputs) ->
            Enum.map(outputs, &ontology/1)

          _ ->
            []
        end
      end)

    Enum.reduce_while(lens_ontologies ++ reflection_ontologies, :ok, fn ontology, :ok ->
      case reserved_entity_kind(ontology) do
        nil -> {:cont, :ok}
        kind -> {:halt, {:error, {:reserved_entity_kind, kind}}}
      end
    end)
  end

  defp reserved_entity_kind(ontology)
       when is_atom(ontology) do
    if Code.ensure_loaded?(ontology) and function_exported?(ontology, :__ontology__, 0) do
      ontology.__ontology__()
      |> Map.get(:entity_types, [])
      |> Enum.find_value(fn
        %{name: name} when name in ["Entity", "Episodic", "Community"] -> name
        _ -> nil
      end)
    end
  end

  defp reserved_entity_kind(_ontology), do: nil

  defp reject_retired_selection!(:destinations, "operator") do
    raise ArgumentError,
          "Destination \"operator\" was retired; migrate its graph and select \"personal\""
  end

  defp reject_retired_selection!(:lenses, name) when name in ["operator", "default"] do
    raise ArgumentError,
          "Lens #{inspect(name)} was retired; select \"personal-chat\" or direct memory_add"
  end

  defp reject_retired_selection!(_collection, _name), do: :ok

  defp fetch_definition!(owner, collection, name) do
    reject_retired_selection!(collection, name)

    case call!(owner, {:fetch, collection, name}) do
      {:ok, definition} -> definition
      {:error, reason} -> raise ArgumentError, inspect(reason)
    end
  end

  defp fetch_definitions!(owner, collection, names) do
    Enum.each(names, &reject_retired_selection!(collection, &1))

    case call!(owner, {:fetch_many, collection, names}) do
      {:ok, definitions} -> definitions
      {:error, reason} -> raise ArgumentError, inspect(reason)
    end
  end

  defp fetch_definitions(index, collection, names) do
    names
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, []}, fn name, {:ok, definitions} ->
      case Map.fetch(index, name) do
        {:ok, definition} -> {:cont, {:ok, [definition | definitions]}}
        :error -> {:halt, {:error, {:unknown_definition, collection, name}}}
      end
    end)
    |> case do
      {:ok, definitions} -> {:ok, Enum.reverse(definitions)}
      {:error, _reason} = error -> error
    end
  end

  defp fetch_writer_lenses(definitions, kind, names) do
    case fetch_definitions(definitions.lenses, :lenses, names) do
      {:error, {:unknown_definition, :lenses, name}} ->
        {:error, {:unknown_lens_writer, kind, "lens:" <> name}}

      resolved ->
        resolved
    end
  end

  defp resolve_search_destinations(definitions, []) do
    {:ok, definitions.destination_list}
  end

  defp resolve_search_destinations(definitions, names) do
    fetch_definitions(definitions.destinations, :destinations, names)
  end

  defp validate_reflection_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Keyword.keys(opts) -- @consumer_reflection_options do
        [] -> :ok
        unsupported -> {:error, {:unsupported_reflection_options, Enum.uniq(unsupported)}}
      end
    else
      {:error, {:invalid_reflection_options, opts}}
    end
  end

  defp validate_reflection_options(opts), do: {:error, {:invalid_reflection_options, opts}}

  defp validate_invocation_callback(callback) when is_function(callback, 1), do: :ok

  defp validate_invocation_callback(callback),
    do: {:error, {:invalid_invocation_callback, callback}}

  defp invocation_id(invocation) when is_map(invocation) do
    case field(invocation, :id) do
      id when is_binary(id) ->
        if String.trim(id) == "",
          do: {:error, {:invalid_invocation_id, id}},
          else: {:ok, id}

      id ->
        {:error, {:invalid_invocation_id, id}}
    end
  end

  defp invocation_id(invocation), do: {:error, {:invalid_invocation, invocation}}

  defp validate_operator_id(invocation) do
    operator_id = field(invocation, :operator_id)

    if non_blank?(operator_id),
      do: :ok,
      else: {:error, {:invalid_operator_id, operator_id}}
  end

  defp process_reflection(reflection, invocation, callback, opts, state) do
    production = fn -> state.run_reflection.(reflection, invocation, opts) end

    case retry(production, &match?({:ok, _artefact}, &1)) do
      {:ok, {:ok, artefact}} ->
        output = Enum.find(reflection.outputs, &(&1.kind == :destination))

        delivery = fn ->
          deliver(
            state.deliver_artefact,
            output,
            reflection.name,
            field(invocation, :operator_id),
            artefact,
            delivery_opts(invocation)
          )
        end

        case retry(delivery, &(&1 == :ok)) do
          {:ok, :ok} ->
            report_outcome(state.owner, callback, %{
              invocation_id: field(invocation, :id),
              artefact: artefact,
              outcome: :delivered
            })

          {:abandoned, {:error, reason}} ->
            report_outcome(state.owner, callback, %{
              invocation_id: field(invocation, :id),
              artefact: artefact,
              outcome: {:abandoned, %{stage: :delivery, reason: reason}}
            })
        end

      {:abandoned, {:error, failure}} ->
        outcome =
          if retryable_server_failure?({:error, failure}) or
               non_retryable_client_failure?({:error, failure}) do
            {:abandoned, %{stage: :production, reason: failure}}
          else
            {:production_failed, failure}
          end

        report_outcome(state.owner, callback, %{
          invocation_id: field(invocation, :id),
          outcome: outcome
        })
    end
  end

  # An invocation carrying a reference time is refused at admission when the
  # configured storage cannot store an artefact with one, rather than after its
  # production has spent inference. An injected deliverer is the caller's own.
  defp reference_time_deliverable(invocation, state) do
    if field(invocation, :reference_time) != nil and
         state.deliver_artefact == (&DestinationStorage.put_artefact/5) do
      DestinationStorage.reference_time_support()
    else
      :ok
    end
  end

  # The invocation's reference time, validated at submission, reaches every
  # delivery attempt of its artefact unchanged.
  defp delivery_opts(invocation) do
    case field(invocation, :reference_time) do
      nil -> []
      reference_time -> [reference_time: reference_time]
    end
  end

  defp deliver(deliver_artefact, output, name, operator_id, artefact, opts)
       when is_function(deliver_artefact, 5),
       do: deliver_artefact.(output, name, operator_id, artefact, opts)

  defp deliver(deliver_artefact, output, name, operator_id, artefact, _opts),
    do: deliver_artefact.(output, name, operator_id, artefact)

  defp report_outcome(owner, callback, outcome) do
    if Process.alive?(owner), do: callback.(outcome), else: :ok
  end

  defp retry(operation, success?) do
    clock = Application.get_env(:jido_gralkor, :reflection_retry_clock, &monotonic_now/0)
    sleep = Application.get_env(:jido_gralkor, :reflection_retry_sleep, &Process.sleep/1)
    retry(operation, success?, clock, sleep, clock.(), 1_000, :first_attempt)
  end

  defp retry(operation, success?, clock, sleep, started_at, delay, previous_result) do
    if previous_result != :first_attempt and
         clock.() - started_at >= @reflection_retry_deadline_ms do
      {:abandoned, previous_result}
    else
      result = operation.()

      cond do
        success?.(result) ->
          {:ok, result}

        retryable_server_failure?(result) ->
          remaining = @reflection_retry_deadline_ms - (clock.() - started_at)

          if remaining <= 0 do
            {:abandoned, result}
          else
            sleep.(min(delay, remaining))

            retry(
              operation,
              success?,
              clock,
              sleep,
              started_at,
              min(delay * 2, @maximum_reflection_backoff_ms),
              result
            )
          end

        true ->
          {:abandoned, result}
      end
    end
  end

  defp monotonic_now, do: System.monotonic_time(:millisecond)

  defp retryable_server_failure?({:error, reason}), do: server_status(reason) in 500..599
  defp retryable_server_failure?(_result), do: false

  defp non_retryable_client_failure?({:error, reason}), do: server_status(reason) in 400..499

  defp server_status(%{status: status}), do: normalize_status(status)
  defp server_status(%{"status" => status}), do: normalize_status(status)

  defp server_status(value) when is_map(value),
    do: value |> Map.values() |> Enum.find_value(&server_status/1)

  defp server_status(value) when is_tuple(value) do
    value |> Tuple.to_list() |> Enum.find_value(&server_status/1)
  end

  defp server_status(value) when is_list(value), do: Enum.find_value(value, &server_status/1)
  defp server_status(_value), do: nil

  defp normalize_status(status) when is_integer(status), do: status

  defp normalize_status(status) when is_binary(status) do
    case Integer.parse(status) do
      {integer, ""} -> integer
      _ -> nil
    end
  end

  defp normalize_status(_status), do: nil

  defp field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp field(keyword, key) when is_list(keyword), do: Keyword.get(keyword, key)
  defp field(_, _), do: nil

  defp ontology(definition) do
    case field(definition, :ontology) do
      nil -> Gralkor.DefaultOntology
      configured -> configured
    end
  end

  defp non_blank?(value), do: is_binary(value) and String.trim(value) != ""

  defp duplicate(values) do
    values
    |> Enum.frequencies()
    |> Enum.find_value(fn {value, count} -> if count > 1, do: value end)
  end

  defp call!(owner, message) do
    runtime = runtime_pid!(owner)

    try do
      GenServer.call(runtime, message)
    catch
      :exit, _reason -> runtime_unavailable!(owner)
    end
  end

  defp validation_opts(opts) do
    Keyword.take(opts, [:parse_chain_of_thought])
  end

  defp runtime_pid!(owner) when is_pid(owner) do
    case :global.whereis_name({__MODULE__, owner}) do
      runtime when is_pid(runtime) ->
        runtime

      :undefined ->
        _ = synchronize_owner(owner)

        case :global.whereis_name({__MODULE__, owner}) do
          runtime when is_pid(runtime) -> runtime
          :undefined -> runtime_unavailable!(owner)
        end
    end
  end

  defp runtime_pid!(owner) do
    raise ArgumentError,
          "Gralkor runtime target must be an owning AgentServer PID, got #{inspect(owner)}"
  end

  defp runtime_unavailable!(owner) do
    raise ArgumentError, "Gralkor runtime unavailable for owning AgentServer #{inspect(owner)}"
  end

  defp synchronize_owner(owner) do
    Jido.AgentServer.state(owner)
  catch
    :exit, _reason -> :unavailable
  end

  defp via(owner), do: {:global, {__MODULE__, owner}}
end
