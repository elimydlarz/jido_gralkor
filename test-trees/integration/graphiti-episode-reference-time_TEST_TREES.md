Integration: graphiti-episode-reference-time (src: lib/gralkor/graphiti_pool.ex; integration: test/gralkor/graphiti_episode_reference_time_test.exs)

when add_episode receives a reference time
  then Graphiti receives that time in UTC as the episode's reference time

when add_episode receives no reference time
  then Graphiti receives the time of the write as the episode's reference time

when add_episode receives a reference time with an episode identifier
  then the episode created under that identifier is valid at that time in UTC

when add_episode receives no reference time with an episode identifier
  then the episode created under that identifier is valid at the time of the write

when add_episode repeats an episode identifier whose episode exists without durable extraction completion
  then Graphiti receives the stored episode's valid time as the reference time when the repeat supplies a reference time
  and Graphiti receives the time of the repeat as the reference time when the repeat supplies none
  and the episode keeps its valid time

when add_episode repeats an episode identifier whose extraction is complete
  then the add succeeds without extraction, whatever reference time or none the repeat supplies
  and the episode keeps its valid time

if add_episode receives a reference time that is not a date and time with a time zone
  then an argument error names the reference time and its rejected value
  and Graphiti receives no episode
