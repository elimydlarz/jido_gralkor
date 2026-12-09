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

when a search runs with both an earliest creation time and an earliest event time
  then a fact or an entity is admitted only when it passes both, whichever of the two times is later
  and an episode is admitted only when it passes both
  while the graph's vector indexes are built
    then both times are applied to what the vector indexes give, inside the same query, before its limit
    and the exact queries that answer when too few candidates pass apply both times
    and a lookup that answers alone admits only memory passing both times, whichever is later

when a memory search, which names no group, runs without vector indexes
  where only an earliest creation time is supplied
    then the fact query reads through a range index only the facts created at or after it, before it binds any entity
    and the entity query reads through a range index only the entities created at or after it
  where only an earliest event time is supplied
    then the fact query reads through range indexes only the facts with a time at or after it, before it binds any entity
    and the entity query reads through a range index only the entities created at or after it
  where both times are supplied
    then the fact query returns, in order, what the graph library's own query returns, whichever time is later
    and the fact query reads through a range index only the facts the later time admits, before it binds any entity
    and the earlier time is checked on each fact read, in a form no range index serves
    and when the times are equal, the earliest creation time is the one read through a range index
    and the entity query reads through a range index only the entities created at or after the later time

when a memory search with both times runs while the facts' reference times have no range index, as during a rebuild
  then the fact query reads through the creation-time range index, whichever time is later
  and the fact query returns, in order, what the graph library's own query returns
