# A GDScript runtime error aborts the test that hit it without marking it failed, so a
# run that printed one is not a pass even when the runner exits 0. The error-capture tests
# raise script errors on purpose, and every one of those is raised from
# `test/errors_on_purpose.gd`: the line a `SCRIPT ERROR` prints is allowed only when the line
# under it names that file (an `at:` line always follows one). Any other — the SDK, another
# test, the runner itself — is printed here, and the exit status says so.
/SCRIPT ERROR/ {
  # A SCRIPT ERROR with no `at:` line under it before the next one is a stray too, and the
  # rule below would otherwise overwrite it unread.
  if (pending != "") { print pending; bad = 1 }
  pending = $0
  next
}
pending != "" {
  if ($0 !~ /res:\/\/test\/errors_on_purpose\.gd/) { print pending; print; bad = 1 }
  pending = ""
  next
}
END { if (pending != "") { print pending; bad = 1 } exit bad ? 1 : 0 }
