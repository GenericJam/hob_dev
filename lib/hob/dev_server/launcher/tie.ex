defmodule Hob.DevServer.Launcher.Tie do
  @moduledoc false
  # Ends a launched application when the VM that launched it is gone, however that ended: nothing in a
  # VM runs after SIGKILL, or after Ctrl-C at the break prompt.
  #
  # The port's end of the application's standard input is what tells: the system closes it with the VM.
  # A shell in the background waits for that and sends SIGTERM, then SIGKILL after 5 s. The
  # application takes the place of the shell that started it, so its pid and its exit status are what
  # they would be without this. Its standard input is empty and stays open: the launcher writes nothing
  # there. If it did, the waiting shell would take some of it, as both read the same pipe.
  #
  # Both signals go to the process group, for a command that is a script (`xvfb-run mix run`): it
  # needn't pass them on. Erlang gives each program it starts a session and with it a group of its own,
  # and the shell that waits is in that group, so its id can't have gone to a stranger's meanwhile. It is
  # written as 0, the sender's own; see `Hob.DevServer.Launcher.Signal` for what `kill` can make of a
  # negative number.
  #
  # An application that ended by itself leaves the rest of its group alone: a script may have started
  # the application in the background and be done.
  #
  # There is no such thing on Windows yet: an application there outlives a killed VM.

  # The waiting shell reads the input as 3, because standard input is /dev/null in the background. It is
  # started from a subshell that ends, so the application has no child it doesn't know. `$$` is the
  # application, also in a subshell. The group is checked, because 0 would otherwise be the
  # launching VM's group.
  #
  # `kill` is the shell's own, not a program that could misread `-$$`. It has no `--` before that,
  # which dash and busybox don't take. The 5 s pass also if the application ended at once: others in its
  # group may still need them.
  @script ~S"""
  exec 3<&0
  (
    (
      trap '' HUP INT TERM
      while read -r _; do :; done <&3
      if kill -0 "-$$" && kill -0 "$$"; then
        kill -s TERM 0
        sleep 5
        kill -s KILL 0
      fi
    ) </dev/null >/dev/null 2>&1 &
  )
  exec 3<&-
  exec "$@"
  """

  @doc "The program and arguments that run `executable` with `args` on Unix, tied to this VM."
  @spec command(Path.t(), [String.t()]) :: {Path.t(), [String.t()]}
  def command(executable, args), do: {"/bin/sh", ["-c", @script, "hob-app", executable | args]}
end
