# Reads secrets.env, given as raw lines: an object with the values that are not empty
[inputs | sub("\\s+$"; "") | capture("^(?<key>[A-Z][A-Z0-9_]*)=(?<value>.+)$")] | from_entries
