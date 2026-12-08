defmodule Gralkor.Ingest do
  @moduledoc """
  A request to ingest content through a registered `Gralkor.Lens`.

  `id` is the caller's non-blank, replay-stable identity for this logical
  ingestion. A consumer may reuse it as the invocation identity for a related
  Reflection. `operator_id` identifies the operator whose local Lens group is
  used; global Lenses ignore it for storage placement. `lens` is the registered
  Lens name.
  Gralkor resolves that definition before invoking its ingestion process, so
  callers provide content and source context rather than ontology or group
  details. `source_kind` is the deterministic origin enum: conversations and
  documents carry text, while structured records carry a JSON-compatible map
  or list. It describes provenance, not credibility or truth.

  `reference_time` is optional: the `DateTime` (a date and time with a time
  zone) that the content tells of, such as when a message was sent or a meeting
  took place. Every episode the Lens's ingestion process stores is dated by it,
  and the graph resolves relative dates in the content ("yesterday", "last
  week") against it. Without it, an episode is dated by the time it is written.
  """

  @enforce_keys [:id, :operator_id, :lens, :source_kind, :content, :source_description]
  defstruct [
    :id,
    :operator_id,
    :lens,
    :source_kind,
    :content,
    :source_description,
    :reference_time
  ]

  @type source_kind :: :conversation | :document | :structured_record

  @spec validate_source!(source_kind() | term(), term()) :: :ok
  def validate_source!(kind, content) do
    validate_source_kind!(kind)
    validate_source_content!(kind, content)
  end

  @spec validate_id!(term()) :: :ok
  def validate_id!(id) when is_binary(id) do
    if String.trim(id) == "" do
      raise ArgumentError, "id must be a non-blank string, got #{inspect(id)}"
    end

    :ok
  end

  def validate_id!(id) do
    raise ArgumentError, "id must be a non-blank string, got #{inspect(id)}"
  end

  @spec validate_operator_id!(term()) :: :ok
  def validate_operator_id!(operator_id) when is_binary(operator_id) do
    if String.trim(operator_id) == "" do
      raise ArgumentError,
            "operator_id must be a non-blank string, got #{inspect(operator_id)}"
    end

    :ok
  end

  def validate_operator_id!(operator_id) do
    raise ArgumentError,
          "operator_id must be a non-blank string, got #{inspect(operator_id)}"
  end

  @spec validate_reference_time!(term()) :: :ok
  def validate_reference_time!(nil), do: :ok
  def validate_reference_time!(%DateTime{}), do: :ok

  def validate_reference_time!(reference_time) do
    raise ArgumentError,
          "invalid reference_time #{inspect(reference_time)}: " <>
            "it must be a DateTime, a date and time with a time zone, or nil"
  end

  @spec encode_content!(source_kind(), String.t() | map() | list()) :: String.t()
  def encode_content!(:structured_record, content), do: Jason.encode!(content)
  def encode_content!(_kind, content), do: content

  defp validate_source_kind!(kind) when kind in [:conversation, :document, :structured_record],
    do: :ok

  defp validate_source_kind!(kind) do
    raise ArgumentError,
          "invalid source kind #{inspect(kind)}; expected :conversation, :document, or :structured_record"
  end

  defp validate_source_content!(kind, content)
       when kind in [:conversation, :document] and is_binary(content),
       do: :ok

  defp validate_source_content!(:structured_record, content)
       when is_map(content) or is_list(content) do
    case Jason.encode(content) do
      {:ok, _json} -> :ok
      {:error, _reason} -> invalid_source_content!(:structured_record, content)
    end
  end

  defp validate_source_content!(kind, content), do: invalid_source_content!(kind, content)

  defp invalid_source_content!(kind, content) do
    raise ArgumentError,
          "invalid source content for #{kind}: #{inspect(content)}"
  end

  @type t ::
          %__MODULE__{
            id: String.t(),
            operator_id: String.t(),
            lens: String.t(),
            source_kind: :conversation,
            content: String.t(),
            source_description: String.t(),
            reference_time: DateTime.t() | nil
          }
          | %__MODULE__{
              id: String.t(),
              operator_id: String.t(),
              lens: String.t(),
              source_kind: :document,
              content: String.t(),
              source_description: String.t(),
              reference_time: DateTime.t() | nil
            }
          | %__MODULE__{
              id: String.t(),
              operator_id: String.t(),
              lens: String.t(),
              source_kind: :structured_record,
              content: map() | list(),
              source_description: String.t(),
              reference_time: DateTime.t() | nil
            }
end
