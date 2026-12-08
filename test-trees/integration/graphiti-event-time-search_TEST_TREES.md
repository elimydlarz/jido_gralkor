Integration: graphiti-event-time-search (src: lib/gralkor/graphiti_pool.ex; integration: test/gralkor/graphiti_event_time_search_test.exs)

when a graph's indexes are built
  then the reference times of its facts have a range index
  and building them again succeeds

when a search runs with an earliest event time
  then a fact is admitted only when the time it became true, else its episode's reference time, else its creation time, is at or after it
  and an entity is admitted only when it was created at or after it
  and an episode is admitted only when its reference time is at or after it
  and each admission is applied inside its query, before its limit
  and an earliest creation time and included and excluded writers are applied in the same queries
  while the graph's fact vector index is built
    then the earliest event time is applied to what the vector index gives, inside the same query
  while the graph's fact vector index is not built
    then the fact query returns the facts, in order, that the graph library's own query returns under the same restrictions
    and the fact query finds its facts through the range indexes of their times before it reads any entity
