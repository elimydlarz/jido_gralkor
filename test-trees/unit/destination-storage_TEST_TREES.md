Unit: destination-storage (src: lib/gralkor/destination/storage.ex; unit: test/gralkor/destination/storage_test.exs)

when an artefact is put with no reference time
  then the selected storage receives the output, Reflection name, operator, and artefact through its four-argument put
  and a storage that implements only the four-argument put stores it
  and an explicit nil reference time is the same as none

when an artefact is put with a reference time
  then the selected storage receives the output, Reflection name, operator, artefact, and that reference time through its five-argument put
  and the reference time reaches the storage unchanged, whatever its time zone

if an artefact is put with a reference time that is not a date and time with a time zone
  then an argument error names the reference time and its rejected value
  and the storage receives nothing

if an artefact is put with a reference time to a storage that implements only the four-argument put
  then the put returns an error naming the reference time and that storage
  and the storage receives nothing

when a caller asks whether a storage can store an artefact with a reference time
  then a storage that implements the five-argument put is supported
  and a storage that implements only the four-argument put is reported with an error naming the reference time and that storage
  and without a storage named, the configured Destination storage is the one asked about
