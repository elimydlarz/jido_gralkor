Integration: graphiti-episode-reference-time (src: lib/gralkor/graphiti_pool.ex; integration: test/gralkor/graphiti_episode_reference_time_test.exs)

when add_episode receives a reference time
  then Graphiti receives that time in UTC as the episode's reference time

when add_episode receives no reference time
  then Graphiti receives the time of the write as the episode's reference time

if add_episode receives a reference time that is not a date and time with a time zone
  then an argument error names the reference time and its rejected value
  and Graphiti receives no episode
