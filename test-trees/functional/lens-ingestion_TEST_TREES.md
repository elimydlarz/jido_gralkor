Functional: lens-ingestion (src: lib/gralkor/client.ex, lib/gralkor/lens/ingestion.ex, lib/gralkor/lens/ingestion/store.ex, lib/gralkor/lens/store.ex, lib/gralkor/lens/storage.ex, lib/gralkor/lens/storage/graphiti.ex, lib/jido_gralkor/runtime.ex; functional: test/functional/lens_ingestion_functional_test.exs)

when information is submitted through a registered Lens
  then the Lens's ingestion process receives the original information and a store bound to that Lens
  and the process may submit no episodes, one episode, or multiple episodes
  and every submitted episode is saved to the selected Lens's Destination
  and every submitted episode is extracted through the selected Lens's ontology
  and every directly submitted episode retains the selected Lens identity as source provenance

where information is submitted directly without a mounted plugin or conversational turn
  then the selected Lens's ingestion process runs without requiring an agent response
  and the caller observes whether ingestion succeeded or failed
  and completed ingestion neither resolves nor invokes configured Reflections

where information is submitted with a reference time
  then every episode it submits is stored with that reference time as the time it tells of

where information is submitted without a reference time
  then every episode it submits is stored with no reference time

where completed representations are requested
  then each successful Store write yields one `Gralkor.IngestedRepresentation`
  and the representations are returned in Store write order

when a Lens ingestion process searches through its bound Store
  then only the selected Lens's Destination graph for the request's operator is searched
  and no more than the requested number of results is returned

if ingestion has a missing or blank ingestion identifier or operator identifier
  then ingestion raises an argument error naming the rejected identifier
  and no Lens ingestion process runs

if ingestion has a reference time that is not a date and time with a time zone
  then ingestion raises an argument error naming the reference time and its rejected value
  and no Lens ingestion process runs

if ingestion selects an invalid Lens
  then ingestion fails before an ingestion process runs or memory is stored

if the selected Lens's ingestion process fails
  then ingestion returns that failure to the caller
  and no fallback write bypasses the selected process
  while one or more Store writes completed before the failure
    then no partial list of `Gralkor.IngestedRepresentation` values is returned
