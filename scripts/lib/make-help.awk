# make help: reads the Makefile. "##@ TEXT" opens a group; "## TEXT" above a target is its line in the list, the "# TEXT" lines below it its details.
# ORRERY_HELP_TARGET (environment): one target, with its details. renamed, until: the old names and their last day.
/^##@ / { group = substr($0, 5); next }
/^## / { line = substr($0, 4); details = ""; next }
/^# / { if (line != "") details = details "  " substr($0, 3) "\n"; next }
/^[a-z][a-z0-9-]*:/ && line != "" {
  name = $0
  sub(/:.*/, "", name)
  if (group != shown) { list = list "\n" group "\n"; shown = group }
  list = list sprintf("  %-24s %s\n", name, line)
  if (name == ENVIRON["ORRERY_HELP_TARGET"]) found = name ": " line "\n" (details == "" ? "" : "\n" details)
  line = ""
  next
}
/^[^\t]/ { line = "" }
END {
  if (ENVIRON["ORRERY_HELP_TARGET"] != "") {
    if (found == "") { printf "✗ no target of that name; make help lists them\n" > "/dev/stderr"; exit 2 }
    printf "%s", found
    exit
  }
  printf "Available Makefile commands:\n%s", list
  if (renamed != "") printf "\nRenamed (until %s): %s\n", until, renamed
}
