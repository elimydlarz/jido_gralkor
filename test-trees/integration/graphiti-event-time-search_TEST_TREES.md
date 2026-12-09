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
    then both times are applied to what the fact and entity vector indexes give, inside the same query, before its limit
    and the fact and entity queries that answer when too few of what the vector indexes give pass apply both times

when a memory search, which names no group, runs while the graph's vector indexes are not built
  where only an earliest creation time is supplied
    then the fact query reads through the facts' creation-time index only the facts created at or after it, before it reads any entity
    and the entity query reads through the entities' creation-time index only the entities created at or after it
  where only an earliest event time is supplied
    then the fact query reads through the range indexes of the facts' times only the facts with one of those times at or after it, before it reads any entity
    and the entity query reads through the entities' creation-time index only the entities created at or after it
  where both an earliest creation time and an earliest event time are supplied
    then the fact query returns the facts, in order, that the graph library's own query returns under the same restrictions, whichever of the two times is later
    and the fact query reads through a range index only the facts the later of the two times admits, before it reads any entity
    and the earlier of the two times is checked on each fact read, in a form no range index serves
    and when the two times are equal, the earliest creation time is the one read through the range index
    and the entity query reads through the entities' creation-time index only the entities created at or after the later of the two times
